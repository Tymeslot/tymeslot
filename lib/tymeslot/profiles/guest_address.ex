defmodule Tymeslot.Profiles.GuestAddress do
  @moduledoc """
  How a host addresses their guests (German *Sie* or *du*), as the form
  `Tymeslot.AddressForm` renders text in.

  The host's own choice (`guest_address_form` on the profile) wins. A host who
  never chose follows the instance default, the `:booking_address_form` app
  setting. Both store `"usual"`, `"informal"` or `"formal"`, and `"usual"`,
  each language's usual form, is the form `nil`. Any other stored value, which
  a rolled-back release can leave behind, reads as `"usual"`.
  """

  alias Tymeslot.AddressForm
  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings.Choices
  alias Tymeslot.Profiles

  @doc """
  The form for the guests of `profile`, which may be a plain map (a demo
  organiser) or `nil`.
  """
  @spec of_profile(map() | nil) :: AddressForm.form() | nil
  def of_profile(profile), do: profile |> chosen() |> to_form()

  @doc "The form for the guests of the user `user_id`."
  @spec for_host(integer() | nil) :: AddressForm.form() | nil
  def for_host(nil), do: instance_default()
  def for_host(user_id), do: user_id |> Profiles.get_profile() |> of_profile()

  @doc "The form for the guests of a host who never chose one."
  @spec instance_default() :: AddressForm.form() | nil
  def instance_default, do: to_form(instance_choice())

  @doc """
  The form a page on `surface` starts in, before its host is known: the
  instance default on a booking page, none on the app's own pages, whose
  reader is the host.
  """
  @spec default_for(:admin | :booking) :: AddressForm.form() | nil
  def default_for(:booking), do: instance_default()
  def default_for(:admin), do: nil

  @doc """
  The choice in force for `profile`, as the settings pages show it: the host's
  own, else the instance default.
  """
  @spec chosen(map() | nil) :: String.t()
  def chosen(profile) do
    case profile && Map.get(profile, :guest_address_form) do
      nil -> instance_choice()
      own -> known(own)
    end
  end

  defp instance_choice, do: known(AppEnv.get_env(:tymeslot, :booking_address_form))

  defp known(choice) do
    if choice in Choices.address_forms(), do: choice, else: "usual"
  end

  defp to_form("informal"), do: :informal
  defp to_form("formal"), do: :formal
  defp to_form("usual"), do: nil
end
