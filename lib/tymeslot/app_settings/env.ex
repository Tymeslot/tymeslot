defmodule Tymeslot.AppSettings.Env do
  @moduledoc """
  Projection layer between admin-editable settings and the Application env.

  Owns the purely mechanical side of `Tymeslot.AppSettings`: the built-in
  defaults, the map from each setting key to its location in the Application
  env (`config_path/1`), the read/write/delete of those locations, and the
  per-BEAM baseline snapshot used to restore the original config value when an
  override is cleared.

  This module knows nothing about policy — no lockout guard, no auth or
  payment checks. It is the single place that touches `Application.*_env` and
  `:persistent_term` for settings, so the context can stay focused on
  orchestration and rules.

  ## Baseline snapshot

  The baseline is the config-layer value in effect before any DB override.
  It is captured once per BEAM lifetime in `:persistent_term` (purpose-built
  for read-heavy, write-rare configuration data) so a cleared override can
  restore the original config value.

  ## Pinned settings

  A setting whose environment variable the operator set is *pinned*:
  `config/runtime.exs` lists it in `:env_pinned_settings`, and every write
  here skips it, so its config value stands whatever the DB holds.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings.AppSettingsSchema
  alias Tymeslot.AppSettings.CaptchaProviderDefault

  # Sentinel marking "no baseline captured yet" — distinct from a captured
  # `:error` (the key had no config value to snapshot).
  @baseline_sentinel :__app_settings_baseline_not_captured__

  @doc """
  Built-in default for a setting, used when neither the DB nor the
  application config provides a value.
  """
  @spec default_for(atom()) :: term()
  def default_for(:registration_enabled), do: true
  def default_for(:password_auth_enabled), do: true
  def default_for(:google_auth_enabled), do: false
  def default_for(:github_auth_enabled), do: false
  def default_for(:oauth_auth_enabled), do: false
  def default_for(:captcha_signup_enabled), do: false
  def default_for(:captcha_booking_enabled), do: false
  def default_for(:recaptcha_signup_min_score), do: 0.3
  def default_for(:recaptcha_booking_min_score), do: 0.3

  # Computed from the process environment at call time. It is a fallback, not
  # a config value: `read/1` applies it only when no config layer holds one,
  # and `fetch_config/1` (which feeds the baseline) never sees it.
  def default_for(:captcha_provider),
    do: CaptchaProviderDefault.compute(CaptchaProviderDefault.env())

  def default_for(:altcha_difficulty), do: "standard"
  def default_for(:admin_alerts_enabled), do: false
  def default_for(:admin_alert_email), do: nil
  def default_for(:meeting_payments_enabled), do: false
  def default_for(:custom_sender_enabled), do: false
  def default_for(:custom_sender_google_enabled), do: false
  def default_for(:custom_sender_microsoft_enabled), do: false
  def default_for(:booking_analytics_enabled), do: false

  # Email branding. A nil accent and logo mean "use what ships"; the brand
  # name has a real default because it is substituted into user-facing copy
  # and every caller would otherwise repeat the same fallback string.
  def default_for(:email_brand_accent), do: nil
  def default_for(:email_brand_name), do: "Tymeslot"
  def default_for(:email_logo_path), do: nil

  # Per-surface locale fallbacks. Nil means "no override": `Tymeslot.Locales`
  # then falls back to the instance-wide `:locales` default.
  def default_for(:admin_default_locale), do: nil
  def default_for(:booking_default_locale), do: nil

  # How guests are addressed when their host never chose. Nil means "usual",
  # each language's usual form (`Tymeslot.Profiles.GuestAddress`).
  def default_for(:booking_address_form), do: nil

  @doc """
  Reads the effective config-layer value for `key`, handling both top-level
  and nested keys and falling back to the built-in default.
  """
  @spec read(atom()) :: term()
  def read(key) do
    case config_path(key) do
      [top] ->
        case AppEnv.fetch_env(:tymeslot, top) do
          {:ok, value} -> value
          :error -> default_for(key)
        end

      [parent, child] ->
        :tymeslot
        |> AppEnv.get_env(parent, [])
        |> Keyword.get_lazy(child, fn -> default_for(key) end)
    end
  end

  @doc """
  The environment variable that fixes `key`, or `nil` when the admin settings
  page may change it.
  """
  @spec pinned_var(atom()) :: String.t() | nil
  def pinned_var(key) do
    :tymeslot
    |> AppEnv.get_env(:env_pinned_settings, %{})
    |> Map.get(key)
  end

  @doc """
  Whether an environment variable fixes `key`.
  """
  @spec pinned?(atom()) :: boolean()
  def pinned?(key), do: pinned_var(key) != nil

  @doc """
  Returns the captured baseline for `key` as `{:ok, value}` (a config value was
  snapshotted), `:error` (no config value existed at snapshot time), or
  `:not_captured` (no snapshot has been taken yet).
  """
  @spec baseline_value(atom()) :: {:ok, term()} | :error | :not_captured
  def baseline_value(key) do
    case :persistent_term.get(baseline_term(key), @baseline_sentinel) do
      @baseline_sentinel -> :not_captured
      captured -> captured
    end
  end

  # Test seam: replaces `key`'s captured baseline (`{:ok, value}`, `:error`, or
  # `:not_captured` to forget it) and returns the previous one, so a test can
  # restore it.
  @doc false
  @spec put_baseline(atom(), {:ok, term()} | :error | :not_captured) ::
          {:ok, term()} | :error | :not_captured
  def put_baseline(key, captured) do
    previous = baseline_value(key)

    case captured do
      :not_captured -> :persistent_term.erase(baseline_term(key))
      value -> :persistent_term.put(baseline_term(key), value)
    end

    previous
  end

  @doc """
  Snapshots the current config-layer value for every editable key. The
  baseline is only captured once per BEAM lifetime; subsequent calls are
  no-ops for already-captured keys.
  """
  @spec capture_baselines() :: :ok
  def capture_baselines do
    Enum.each(keys(), &capture_baseline/1)
  end

  @doc """
  Applies the DB overrides in `settings` over the baseline: a non-nil value is
  written to the Application env, a nil clears the override and restores the
  snapshotted baseline. Pinned keys are left untouched. Used at boot by
  `AppSettings.load!/0`.
  """
  @spec apply_overrides(map()) :: :ok
  def apply_overrides(settings) do
    Enum.each(keys(), fn key -> apply_override(key, Map.get(settings, key)) end)
  end

  @doc """
  Applies all setting overrides from `settings` to the Application env in a
  way that avoids the TOCTOU window for nested keys. Keys that share a parent
  keyword list (e.g. :social_auth, :recaptcha, :captcha) are merged together before
  being written, so each parent key receives exactly one `Application.put_env`
  call rather than a sequence of read-modify-write operations that concurrent
  updates could interleave. Pinned keys are left untouched.
  """
  @spec flush_overrides(map()) :: :ok
  def flush_overrides(settings) do
    {top_level, nested_by_parent} = partition_keys_by_layout()

    Enum.each(top_level, &apply_override(&1, Map.get(settings, &1)))

    Enum.each(nested_by_parent, fn {parent, keys} ->
      flush_nested_parent(parent, keys, settings)
    end)
  end

  defp keys, do: AppSettingsSchema.editable_fields()

  defp capture_baseline(key) do
    term = baseline_term(key)

    case :persistent_term.get(term, @baseline_sentinel) do
      @baseline_sentinel -> :persistent_term.put(term, fetch_config(key))
      _existing -> :ok
    end
  end

  defp apply_override(key, value) do
    cond do
      pinned?(key) -> :ok
      is_nil(value) -> restore_baseline(key)
      true -> write(key, value)
    end
  end

  defp restore_baseline(key) do
    case baseline_value(key) do
      {:ok, value} -> write(key, value)
      :error -> delete(key)
      :not_captured -> :ok
    end
  end

  defp partition_keys_by_layout do
    Enum.reduce(keys(), {[], %{}}, fn key, {top_acc, nested_acc} ->
      case config_path(key) do
        [_top] -> {[key | top_acc], nested_acc}
        [parent, _child] -> {top_acc, Map.update(nested_acc, parent, [key], &[key | &1])}
      end
    end)
  end

  defp flush_nested_parent(parent, keys, settings) do
    current = node_keyword(parent)
    merged = Enum.reduce(keys, current, &merge_nested_child(&2, &1, settings))
    Application.put_env(:tymeslot, parent, merged)
  end

  defp merge_nested_child(kw, key, settings) do
    [_parent, child] = config_path(key)

    cond do
      pinned?(key) -> kw
      is_nil(Map.get(settings, key)) -> restore_nested_child_baseline(kw, key, child)
      true -> Keyword.put(kw, child, Map.fetch!(settings, key))
    end
  end

  defp restore_nested_child_baseline(kw, key, child) do
    case baseline_value(key) do
      {:ok, value} -> Keyword.put(kw, child, value)
      :error -> Keyword.delete(kw, child)
      :not_captured -> kw
    end
  end

  # Projection from setting key to its location in the Application env.
  # Single-atom paths live at the top level; two-atom paths live nested
  # under a parent keyword list (e.g. `:social_auth` / `:recaptcha`).
  defp config_path(:google_auth_enabled), do: [:social_auth, :google_enabled]
  defp config_path(:github_auth_enabled), do: [:social_auth, :github_enabled]
  defp config_path(:oauth_auth_enabled), do: [:social_auth, :oauth_enabled]
  defp config_path(:captcha_signup_enabled), do: [:captcha, :signup_enabled]
  defp config_path(:captcha_booking_enabled), do: [:captcha, :booking_enabled]
  defp config_path(:captcha_provider), do: [:captcha, :provider]
  defp config_path(:altcha_difficulty), do: [:captcha, :altcha_difficulty]
  defp config_path(:recaptcha_signup_min_score), do: [:recaptcha, :signup_min_score]
  defp config_path(:recaptcha_booking_min_score), do: [:recaptcha, :booking_min_score]
  defp config_path(key), do: [key]

  # The baseline and every write work on the node-wide env, never on a test's
  # own override of it: a write goes to the whole node, and so does the
  # baseline it may later restore.
  defp fetch_config(key) do
    case config_path(key) do
      [top] ->
        AppEnv.fetch_node_env(:tymeslot, top)

      [parent, child] ->
        case AppEnv.fetch_node_env(:tymeslot, parent) do
          {:ok, kw} when is_list(kw) -> Keyword.fetch(kw, child)
          _other -> :error
        end
    end
  end

  defp write(key, value) do
    case config_path(key) do
      [top] ->
        Application.put_env(:tymeslot, top, value)

      [parent, child] ->
        Application.put_env(:tymeslot, parent, Keyword.put(node_keyword(parent), child, value))
    end
  end

  defp delete(key) do
    case config_path(key) do
      [top] ->
        Application.delete_env(:tymeslot, top)

      [parent, child] ->
        Application.put_env(:tymeslot, parent, Keyword.delete(node_keyword(parent), child))
    end
  end

  defp node_keyword(parent) do
    case AppEnv.fetch_node_env(:tymeslot, parent) do
      {:ok, kw} -> kw
      :error -> []
    end
  end

  defp baseline_term(key), do: {__MODULE__, :baseline, key}
end
