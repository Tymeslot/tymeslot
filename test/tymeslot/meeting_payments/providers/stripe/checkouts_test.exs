defmodule Tymeslot.MeetingPayments.Providers.Stripe.CheckoutsTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :payments

  alias Tymeslot.MeetingPayments.Providers.Stripe.Checkouts

  test "locale/1 maps known locales and falls back to auto" do
    assert Checkouts.locale(nil) == "auto"
    assert Checkouts.locale("uk") == "auto"
    assert Checkouts.locale("en") == "en"
    assert Checkouts.locale("de") == "de"
    assert Checkouts.locale("fr") == "fr"
    assert Checkouts.locale("it") == "it"
    assert Checkouts.locale("cs") == "cs"
    assert Checkouts.locale("pl") == "pl"
    assert Checkouts.locale("pt") == "pt-BR"
    assert Checkouts.locale("pt_PT") == "pt"
    assert Checkouts.locale("es") == "es"
    assert Checkouts.locale("nl") == "nl"
  end
end
