defmodule Tymeslot.MeetingPayments.ProvidersTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :payments

  import Tymeslot.Factory

  alias Tymeslot.FakePaymentProvider
  alias Tymeslot.MeetingPayments.Provider
  alias Tymeslot.MeetingPayments.ProviderKey
  alias Tymeslot.MeetingPayments.Providers

  test "every provider a row can record has a module with every callback" do
    assert [_key | _more] = keys = ProviderKey.all()

    for key <- keys do
      module = Providers.module_for(key)
      {:module, ^module} = Code.ensure_loaded(module)

      missing =
        Enum.reject(Provider.behaviour_info(:callbacks), fn {name, arity} ->
          function_exported?(module, name, arity)
        end)

      assert missing == [], "#{inspect(module)} lacks #{inspect(missing)}"
    end
  end

  test "a payment and an account are settled with the provider they record" do
    assert Providers.module_for(build(:booking_payment, provider: :stripe)) == Providers.Stripe
    assert Providers.module_for(build(:connect_account, provider: :stripe)) == Providers.Stripe
  end

  test "a key with no module raises rather than falling back to another provider" do
    assert_raise KeyError, fn -> Providers.module_for(:unregistered) end
  end

  test "any_configured?/0 is whether one of the providers can be reached" do
    FakePaymentProvider.install()
    assert Providers.any_configured?()

    FakePaymentProvider.install(configured?: fn -> false end)
    refute Providers.any_configured?()
  end
end
