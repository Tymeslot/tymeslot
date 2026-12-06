defmodule TymeslotWeb.Hooks.LocaleHookSurfaceTest do
  @moduledoc """
  The two `LocaleHook` variants: `:default` on the booking surface, `:admin`
  on the admin surface, each with its own acceptance and fallback.
  """

  # Not async: puts a booking-only locale and the surface defaults into the
  # app env.
  use ExUnit.Case, async: false
  @moduletag :i18n
  @moduletag :hooks
  @moduletag sync: :app_env

  import Tymeslot.ConfigTestHelpers, only: [with_config: 3]
  import Tymeslot.LocaleTestHelpers

  alias TymeslotWeb.Hooks.LocaleHook

  defp socket do
    %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
  end

  setup :with_booking_only_dutch

  setup do
    with_config(:tymeslot, :admin_default_locale, "de")
    with_config(:tymeslot, :booking_default_locale, "fr")
  end

  test "the auth pages refuse a booking-only locale" do
    {:cont, socket} = LocaleHook.on_mount(:admin, %{"locale" => "nl"}, %{}, socket())

    assert socket.assigns.locale == "de"
    assert socket.assigns.locale_param == nil
    assert socket.assigns.locale_choice == nil
  end

  test "the admin variant falls back to the admin default, past a booking-only dead render" do
    {:cont, socket} = LocaleHook.on_mount(:admin, %{}, %{"locale" => "nl"}, socket())

    assert socket.assigns.locale == "de"
  end

  test "the booking variant applies a booking-only locale" do
    {:cont, socket} = LocaleHook.on_mount(:default, %{"locale" => "nl"}, %{}, socket())

    assert socket.assigns.locale == "nl"
    assert socket.assigns.locale_param == "nl"
  end

  test "the booking variant falls back to the booking default" do
    {:cont, socket} = LocaleHook.on_mount(:default, %{}, %{}, socket())

    assert socket.assigns.locale == "fr"
  end
end
