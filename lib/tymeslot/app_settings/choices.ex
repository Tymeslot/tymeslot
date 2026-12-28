defmodule Tymeslot.AppSettings.Choices do
  @moduledoc """
  The values the string-choice settings accept, in one place so the changeset
  and the environment pins cannot drift apart.

  A leaf module on purpose: `EnvPins` reads these at compile time, and it must
  not take a compile-time dependency on the schema, which would add a
  compile-connected edge to the build.
  """

  @captcha_providers ~w(none recaptcha altcha)
  @altcha_difficulties ~w(low standard high)
  @address_forms ~w(usual informal formal)

  @doc "The values `captcha_provider` accepts."
  @spec captcha_providers() :: [String.t()]
  def captcha_providers, do: @captcha_providers

  @doc "The values `altcha_difficulty` accepts."
  @spec altcha_difficulties() :: [String.t()]
  def altcha_difficulties, do: @altcha_difficulties

  @doc """
  The values `booking_address_form` accepts, and a profile's
  `guest_address_form` with it (`Tymeslot.Profiles.GuestAddress`).
  """
  @spec address_forms() :: [String.t()]
  def address_forms, do: @address_forms
end
