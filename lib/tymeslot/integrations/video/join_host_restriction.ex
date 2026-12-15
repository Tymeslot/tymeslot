defmodule Tymeslot.Integrations.Video.JoinHostRestriction do
  @moduledoc """
  Keeps a new account's video links on well-known meeting services.

  The address an organiser types for a video integration (a custom meeting
  link, a Jitsi, MiroTalk or Nextcloud Talk server: the provider's
  `credential_spec/0` `url_fields`) becomes the Join button in the booking
  emails the platform sends under its own name. An account anyone could open
  a minute ago is the obvious way to put a phishing page behind that button,
  so while `config :tymeslot, :restrict_new_account_video_hosts` is on, an
  account whose `Tymeslot.AccountLimits.AccountStanding` is `:new` may only point
  one at a known meeting service (`Tymeslot.Integrations.Video.JoinHosts`).
  Older and trusted accounts are not restricted.

  The rule applies when an address is saved, and only to an address whose
  host changes: a link that already exists keeps working, and saving it again
  unchanged, or with only its path changed, is never refused. The switch is
  off by default because a self-hosted Jitsi or MiroTalk is a self-hosted
  install's usual video service, which the rule would refuse its new
  accounts.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AccountLimits.AccountStanding
  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.Video.JoinHosts
  alias Tymeslot.Integrations.Video.ProviderConfig

  @doc """
  Checks the addresses `changes` would save on a `provider` integration of
  `user_id`, against the `stored` integration (`%{}` for a new one).
  """
  @spec check(pos_integer(), atom() | String.t(), map(), map()) ::
          :ok | {:error, {:not_permitted, String.t()}}
  def check(user_id, provider, changes, stored \\ %{}) do
    if enabled?() and new_unknown_host?(provider, changes, stored) and
         AccountStanding.tier(user_id) == :new do
      {:error, {:not_permitted, refusal_message()}}
    else
      :ok
    end
  end

  @doc "Whether the restriction is switched on."
  @spec enabled?() :: boolean()
  def enabled?, do: AppEnv.get_env(:tymeslot, :restrict_new_account_video_hosts, false) == true

  defp new_unknown_host?(provider, changes, stored) do
    Enum.any?(url_fields(provider), fn field ->
      case Map.get(changes, field) do
        url when is_binary(url) and url != "" ->
          JoinHosts.host(url) != JoinHosts.host(Map.get(stored, field)) and
            not JoinHosts.known?(url)

        _absent ->
          false
      end
    end)
  end

  defp url_fields(provider) do
    with {:ok, type} <- ProviderConfig.parse_known(provider),
         module when module != nil <- ProviderConfig.get_provider_module(type) do
      module.credential_spec().url_fields
    else
      _unknown -> []
    end
  end

  defp refusal_message do
    dgettext(
      "integrations_video",
      "While your account is new, video links can only point to a well-known meeting service, such as Zoom, Google Meet, Microsoft Teams, Webex, Whereby or meet.jit.si. This keeps people from using new accounts to send links to unknown sites. You can use your own address once your account is a few days old."
    )
  end
end
