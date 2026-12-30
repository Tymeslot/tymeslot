defmodule Tymeslot.AppSettings.LockoutPolicy do
  @moduledoc """
  Refuses any settings update that would leave an install with no way for an
  admin to sign in.

  Lives apart from `Tymeslot.AppSettings`, which owns reading, writing and
  projecting settings: this is an authentication policy that happens to be
  enforced on a settings write.

  Two evaluation points, deliberately different:

    * the **commit path**, where `AppSettings` passes this as the guard
      callback to `AppSettingsQueries.update_settings/3`. It runs inside the
      `FOR UPDATE` transaction against the merged, about-to-be-committed row,
      so two concurrent admin saves serialise on the row lock and the second
      sees the first one's effect.
    * the **read path**, where the admin UI asks which toggles to grey out in
      advance. That one evaluates against the current row plus the proposed
      attributes, and carries no consistency risk: the authoritative check
      still runs under the lock.

  `would_cause_lockout?/2` also carries the `meeting_payments_enabled` guard:
  not an authentication path, but this is the only point `update/1` checks
  the merged, about-to-be-committed row, so a race-conditioned enable with no
  Stripe platform credentials configured is refused here too rather than
  only being greyed out in the UI.
  """

  alias Tymeslot.AppSettings.Env
  alias Tymeslot.Auth.AdminRoles
  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.MeetingPayments

  @doc """
  Whether applying `attrs` on top of `merged_row` would leave no admin able to
  sign in, or would enable meeting payments with no Stripe platform
  credentials configured.

  A sign-in path only counts while it is switched on, configured, and admits
  some admin (`AdminRoles.any_admin_can_sign_in?/1`). A provider nobody has an
  identity at is no way in, however well it is set up: signing in with it never
  matches an existing account by email. One admin who can still sign in is
  enough, even if others no longer can: that admin can switch their way in back
  on.

  Where the only way in left is a provider that might admit an admin whose
  email is unverified (`AdminRoles.any_admin_might_sign_in?/1`), switching that
  off is refused too.

  Nothing is refused when no admin has a way in as it is, which covers a fresh
  install before its first admin and an admin recovering through a session that
  is still open.
  """
  @spec would_cause_lockout?(map(), map()) :: boolean()
  def would_cause_lockout?(merged_row, attrs) do
    paths = usable_signin_paths()
    paths_after = usable_signin_paths_after(merged_row, attrs)

    lost?(&AdminRoles.any_admin_can_sign_in?/1, paths, paths_after) or
      lost?(&AdminRoles.any_admin_might_sign_in?/1, paths, paths_after) or
      meeting_payments_would_be_unusable?(merged_row, attrs)
  end

  defp lost?(way_in?, paths, paths_after), do: way_in?.(paths) and not way_in?.(paths_after)

  @typedoc "A way to sign in: with a password, or with a provider."
  @type signin_path :: :password | :google | :github | :oauth

  @auth_keys [
    :password_auth_enabled,
    :google_auth_enabled,
    :github_auth_enabled,
    :oauth_auth_enabled
  ]

  @sso_providers %{
    google: :google_auth_enabled,
    github: :github_auth_enabled,
    oauth: :oauth_auth_enabled
  }

  @doc """
  The authentication settings an environment variable fixes, as `{key, var}`
  pairs, when the settings now in effect leave no admin a way to sign in.

  Empty when some admin can sign in or might
  (`AdminRoles.any_admin_might_sign_in?/1`), when no admin exists, or when no
  authentication setting is pinned. The guard in `would_cause_lockout?/2`
  stops the admin page from causing a lockout, but it cannot stop an
  operator's environment from causing one at boot: an install that switched
  password sign-in off and SSO on from the admin page is locked out once a
  variable pins SSO off. Removing or correcting the variables returned here,
  then restarting, is the way back in. A lockout no pin is involved in is the
  database's doing, and nothing here reports it.

  Reads the Application env, so call it after `AppSettings.load!/0`.
  """
  @spec pins_blocking_sign_in() :: [{atom(), String.t()}]
  def pins_blocking_sign_in do
    pins = for key <- @auth_keys, var = Env.pinned_var(key), do: {key, var}

    if pins != [] and AdminRoles.any_admin?() and
         not AdminRoles.any_admin_might_sign_in?(usable_signin_paths()),
       do: pins,
       else: []
  end

  # Mirrors `locked_states_for(:meeting_payments_enabled, ...)` below so the
  # UI hint and the actual write-path enforcement cannot drift apart: a
  # concurrent request that races past the UI's greyed-out toggle must still
  # be refused here, under the row lock. Gated on the update itself setting
  # the key (rather than the *effective* value) so this stays scoped to
  # payments writes: an install that already has meeting payments enabled
  # without Stripe credentials must still be able to save unrelated settings,
  # and the auth toggles must not grey out because of an unrelated payments
  # misconfiguration.
  defp meeting_payments_would_be_unusable?(_merged_row, attrs) do
    match?({:ok, true}, Map.fetch(attrs, :meeting_payments_enabled)) and
      not MeetingPayments.platform_configured?()
  end

  # An SSO provider only counts as a usable auth path when it is BOTH enabled
  # AND fully configured. Enabling e.g. generic OIDC without its credentials or
  # endpoints produces a login button that cannot complete a sign-in, so it
  # must not satisfy the lockout guard: an admin could otherwise enable such a
  # provider, disable password auth, and brick the install. Mirrors the
  # `MeetingPayments.platform_configured?()` pattern used for the
  # meeting-payments lock.
  defp sso_path_usable?(provider, enabled?),
    do: enabled? == true and Providers.configured?(provider)

  @doc """
  The sign-in paths that are live right now: `:password` when password
  sign-in is switched on, plus each SSO provider (`:google`, `:github`,
  `:oauth`) that is enabled system-wide and fully configured
  (`Tymeslot.Auth.OAuth.Providers.configured?/1`).

  A path being live says nothing about whom it admits. The guards pass the
  result as data to `Tymeslot.Auth.AdminUserQueries`, which counts only the
  admins one of these paths would let in.
  """
  @spec usable_signin_paths() :: [signin_path()]
  def usable_signin_paths, do: signin_paths(&Env.read/1)

  defp usable_signin_paths_after(merged_row, attrs),
    do: signin_paths(&next_effective_value(&1, merged_row, attrs))

  defp signin_paths(read_setting) do
    password = if read_setting.(:password_auth_enabled) == true, do: [:password], else: []

    password ++
      for {provider, key} <- @sso_providers,
          sso_path_usable?(provider, read_setting.(key)),
          do: provider
  end

  @doc """
  The state values `update/1` would currently reject for `key`, so the admin UI
  can grey the matching toggle out in advance rather than surfacing the
  rejection after the click.
  """
  @spec locked_states_for(atom(), map()) :: [boolean()]
  def locked_states_for(:password_auth_enabled, current_row) do
    if would_cause_lockout?(current_row, %{password_auth_enabled: false}), do: [false], else: []
  end

  def locked_states_for(key, current_row)
      when key in [:google_auth_enabled, :github_auth_enabled, :oauth_auth_enabled] do
    if would_cause_lockout?(current_row, %{key => false}), do: [false], else: []
  end

  def locked_states_for(:meeting_payments_enabled, _current_row) do
    if MeetingPayments.platform_configured?(), do: [], else: [true]
  end

  def locked_states_for(_key, _current_row), do: []

  # Computes what the effective value of `key` would be after applying `attrs`,
  # without performing any side effects. A setting an environment variable
  # fixes keeps its config value whatever the update or the row holds; the
  # row may carry an override stored before the variable was set. Otherwise:
  # an explicit value in the update wins; clearing an override (`nil`) falls
  # back to the captured baseline; an absent key falls back to the value
  # already persisted in the merged row (DB override) or, failing that, the
  # config layer. Evaluating absent keys against `merged_row` rather than the
  # live Application env is what makes the commit-path guard see concurrent
  # writes.
  defp next_effective_value(key, merged_row, attrs) do
    if Env.pinned?(key) do
      Env.read(key)
    else
      case Map.fetch(attrs, key) do
        {:ok, nil} -> baseline_or_default(key)
        {:ok, value} -> value
        :error -> row_value_or_config(key, merged_row)
      end
    end
  end

  defp row_value_or_config(key, merged_row) do
    case Map.get(merged_row, key) do
      nil -> Env.read(key)
      value -> value
    end
  end

  defp baseline_or_default(key) do
    case Env.baseline_value(key) do
      {:ok, value} -> value
      _other -> Env.default_for(key)
    end
  end
end
