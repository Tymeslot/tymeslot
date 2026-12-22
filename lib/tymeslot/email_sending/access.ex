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
  alias Tymeslot.Features
  alias Tymeslot.Integrations.Shared.MicrosoftConfig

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
  itself. Microsoft has a switch of its own, `:custom_sender_microsoft_enabled`
  (pinned by `CUSTOM_SENDER_MICROSOFT_ENABLED`), besides needing the OAuth app:
  calendars use the same app, so its being configured does not say that it may
  send email.
  """
  @spec method_available?(:smtp | :microsoft) :: boolean()
  def method_available?(:smtp), do: true

  def method_available?(:microsoft) do
    AppEnv.get_env(:tymeslot, :custom_sender_microsoft_enabled, false) == true and
      MicrosoftConfig.configured?()
  end

  @doc "`method_available?/1` as a step of a `with`."
  @spec require_method(:smtp | :microsoft) :: :ok | {:error, :method_unavailable}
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
