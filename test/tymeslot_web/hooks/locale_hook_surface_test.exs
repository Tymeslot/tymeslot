defmodule TymeslotWeb.Hooks.LocaleHookSurfaceTest do
  @moduledoc """
  The two `LocaleHook` variants: `:default` on the booking surface, `:admin`
  on the admin surface, each with its own acceptance, fallback and form of
  address.
  """

  use ExUnit.Case, async: true
  @moduletag :i18n
  @moduletag :hooks

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.LocaleTestHelpers

  alias Tymeslot.AddressForm
  alias TymeslotWeb.Hooks.LocaleHook

  defp socket do
    %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
  end

  setup :with_booking_only_dutch

  setup do
    with_scoped_config(:tymeslot, :admin_default_locale, "de")
    with_scoped_config(:tymeslot, :booking_default_locale, "fr")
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

  test "the booking variant starts in the instance's form of address, the admin one in none" do
    with_scoped_config(:tymeslot, :booking_address_form, "informal")

    LocaleHook.on_mount(:default, %{}, %{}, socket())
    assert AddressForm.current() == :informal

    LocaleHook.on_mount(:admin, %{}, %{}, socket())
    assert AddressForm.current() == nil
  end

  test "the booking variant falls back to the booking default" do
    {:cont, socket} = LocaleHook.on_mount(:default, %{}, %{}, socket())

    assert socket.assigns.locale == "fr"
  end
end
