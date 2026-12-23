defmodule Tymeslot.EmailSending.Access do
  @moduledoc """
  Who may send from their own address, and how: the instance's settings, the
  owner's grant, and the state of the owner's account. `Tymeslot.EmailSending` checks
  these before every step towards sending, always against the stored account,
  since a page may outlive a change made in another tab.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending.{AccountProvider, SendingIdentitySchema}
  alias Tymeslot.Features
  alias Tymeslot.Integrations.Shared.OAuthConfig

  # Each method's own switch. An instance's OAuth apps also serve calendars, so
  # one being configured does not say that it may send email.
  @account_settings [
    google: :custom_sender_google_enabled,
    microsoft: :custom_sender_microsoft_enabled
  ]

  @max_id 9_223_372_036_854_775_807

  @doc "See `Tymeslot.EmailSending.deployment_enabled?/0`."
  @spec deployment_enabled?() :: boolean()
  def deployment_enabled?,
    do: AppEnv.get_env(:tymeslot, :custom_sender_enabled, false) == true

  @doc "See `Tymeslot.EmailSending.available?/1`."
  @spec available?(term()) :: boolean()
  def available?(user_id) when is_integer(user_id) and user_id > 0, do: check(user_id) == :ok
  def available?(_user_id), do: false

  @doc """
  Tells a refusal (the instance or the owner's plan does not allow it) from a
  checker that could not answer, which says nothing about the plan.
  """
  @spec check(pos_integer()) :: :ok | :refused | {:error, :feature_access_checker_failed}
  def check(user_id) do
    with true <- deployment_enabled?(),
         :ok <- Features.check_access(user_id, :custom_sender) do
      :ok
    else
      false -> :refused
      {:error, :feature_access_checker_failed} = error -> error
      {:error, _refusal} -> :refused
    end
  end

  @doc "`available?/1` as a step of a `with`."
  @spec require_available(pos_integer()) :: :ok | {:error, :feature_disabled}
  def require_available(user_id) do
    if available?(user_id), do: :ok, else: {:error, :feature_disabled}
  end

  @doc """
  Whether the instance offers sending by `method`. SMTP comes with the feature
  itself. A connected account's method has a switch of its own,
  `:custom_sender_google_enabled` or `:custom_sender_microsoft_enabled` (pinned
  by the environment variables of the same names), and needs the provider's
  OAuth app.
  """
  @spec method_available?(SendingIdentitySchema.method()) :: boolean()
  def method_available?(:smtp), do: true

  def method_available?(method) do
    AppEnv.get_env(:tymeslot, Keyword.fetch!(@account_settings, method), false) == true and
      OAuthConfig.configured?(method)
  end

  @doc """
  Whether the instance and the owner's plan let email leave through the
  owner's switched-on identity of `method`. Without them it leaves from the
  platform. False too when the feature checker cannot answer, as the email
  then waits.
  """
  @spec sending_as?(pos_integer(), SendingIdentitySchema.method()) :: boolean()
  def sending_as?(owner_id, method),
    do: method_available?(method) and check(owner_id) == :ok

  @doc "See `Tymeslot.EmailSending.offered_accounts/0`."
  @spec offered_accounts() :: [AccountProvider.method()]
  def offered_accounts,
    do: @account_settings |> Keyword.keys() |> Enum.filter(&method_available?/1)

  @doc "`method_available?/1` as a step of a `with`."
  @spec require_method(SendingIdentitySchema.method()) :: :ok | {:error, :method_unavailable}
  def require_method(method) do
    if method_available?(method), do: :ok, else: {:error, :method_unavailable}
  end

  @doc "The id of a stored account."
  @spec owner_id(term()) :: {:ok, pos_integer()} | {:error, :invalid_user}
  def owner_id(%UserSchema{id: id}) when is_integer(id) and id > 0 and id <= @max_id,
    do: {:ok, id}

  def owner_id(_user), do: {:error, :invalid_user}

  @doc """
  The stored account of `user`, when it may send from its own address: its
  email is verified and the feature is available to it. The returned account
  is the one to address a test to, never the caller's copy.
  """
  @spec verified_owner(term()) :: {:ok, UserSchema.t()} | {:error, atom()}
  def verified_owner(user) do
    with {:ok, user_id} <- verified_owner_id(user),
         :ok <- require_available(user_id) do
      current_verified_owner(user_id)
    end
  end

  @doc """
  As `verified_owner/1`, for an owner who has also acknowledged how custom
  sending works: what testing and saving an identity requires.
  """
  @spec acknowledged_owner(term()) :: {:ok, UserSchema.t()} | {:error, atom()}
  def acknowledged_owner(user) do
    with {:ok, owner} <- verified_owner(user) do
      if acknowledged?(owner), do: {:ok, owner}, else: {:error, :not_acknowledged}
    end
  end

  @doc "Whether the freshly loaded `owner` holds an acknowledgement."
  @spec acknowledged?(UserSchema.t()) :: boolean()
  def acknowledged?(%UserSchema{custom_sender_acknowledged_at: %DateTime{}}), do: true
  def acknowledged?(%UserSchema{}), do: false

  defp verified_owner_id(%UserSchema{verified_at: %DateTime{}, email: email} = user)
       when is_binary(email) and email != "",
       do: owner_id(user)

  defp verified_owner_id(_user), do: {:error, :unverified_user}

  defp current_verified_owner(user_id) do
    with {:ok, current} <- Auth.get_user(user_id),
         {:ok, ^user_id} <- verified_owner_id(current) do
      {:ok, current}
    else
      {:error, :not_found} -> {:error, :invalid_user}
      error -> error
    end
  end
end
