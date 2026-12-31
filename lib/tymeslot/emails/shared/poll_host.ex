defmodule Tymeslot.Emails.Shared.PollHost do
  @moduledoc """
  The host of a poll as its participant emails present them: the name they
  are sent from, the address replies go to and the form of address used for
  the participant. Expects the poll's `user` and its `profile` preloaded.
  """

  alias Tymeslot.AddressForm
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress
  alias Tymeslot.Profiles.ProfileSchema

  @spec display_name(PollSchema.t()) :: String.t()
  def display_name(%PollSchema{user: %{profile: %ProfileSchema{} = profile}}) do
    case Profiles.public_name(profile) do
      nil -> MjmlEmail.fetch_from_name()
      name -> name
    end
  end

  def display_name(%PollSchema{user: %{name: name}}) when is_binary(name) and name != "",
    do: name

  def display_name(_poll), do: MjmlEmail.fetch_from_name()

  @spec email(PollSchema.t()) :: String.t() | nil
  def email(%PollSchema{user: %{email: email}}), do: email
  def email(_poll), do: nil

  @doc "The form of address the host's participants are written to in."
  @spec address_form(PollSchema.t()) :: AddressForm.form() | nil
  def address_form(%PollSchema{user: %{profile: %ProfileSchema{} = profile}}),
    do: GuestAddress.of_profile(profile)

  def address_form(_poll), do: GuestAddress.instance_default()
end
