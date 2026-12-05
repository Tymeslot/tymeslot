defmodule TymeslotWeb.Plugs.LocalePlugPseudoTest do
  use TymeslotWeb.ConnCase, async: true
  @moduletag :utils

  import Tymeslot.ConfigTestHelpers

  alias TymeslotWeb.Plugs.LocalePlug

  setup do
    on_exit(fn -> Gettext.put_locale(TymeslotWeb.Gettext, "en") end)

    :ok
  end

  defp call_with_locale_param(locale) do
    build_conn()
    |> init_test_session(%{})
    |> Map.put(:params, %{"locale" => locale})
    |> fetch_session()
    |> LocalePlug.call([])
  end

  describe "pseudo locale" do
    test "?locale=pseudo is honoured when pseudo-localisation is enabled" do
      with_scoped_config(:tymeslot, :pseudo_locale_enabled, true)

      conn = call_with_locale_param("pseudo")

      assert conn.assigns.locale == "pseudo"
      assert get_session(conn, :booking_chosen_locale) == "pseudo"
      assert Gettext.get_locale(TymeslotWeb.Gettext) == "pseudo"
    end

    test "?locale=pseudo is rejected when pseudo-localisation is disabled" do
      with_scoped_config(:tymeslot, :pseudo_locale_enabled, false)

      conn = call_with_locale_param("pseudo")

      assert conn.assigns.locale == "en"
    end
  end
end
