defmodule Tymeslot.Branding do
  @moduledoc """
  Whether a user's outgoing material carries "Tymeslot" branding.

  The instance switches branding on with `config :tymeslot, :show_branding`,
  and the `Tymeslot.Branding.Policy` under `:branding_policy` decides for each
  user. Both defaults leave it off.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Branding.NoBranding

  @doc """
  Whether `user_id`'s outgoing material carries the branding. An unknown user
  never gets it, so nobody is branded by a missing id.
  """
  @spec show_branding?(pos_integer() | nil) :: boolean()
  def show_branding?(user_id) when is_integer(user_id) do
    AppEnv.get_env(:tymeslot, :show_branding, false) == true and
      AppEnv.get_env(:tymeslot, :branding_policy, NoBranding).should_show_branding?(user_id)
  end

  def show_branding?(_user_id), do: false
end
