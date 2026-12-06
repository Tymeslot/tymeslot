defmodule TymeslotWeb.Dev.CaptchaController do
  @moduledoc """
  Dev-only switch for the bot-protection provider on a running dev server,
  at `GET /dev/captcha`, for browser test runs that walk the booking page
  under each provider in turn.

  Query parameters, each optional: `provider` (`none`, `recaptcha` or
  `altcha`), `booking` and `signup` (`on` or `off`). Each also takes
  `default`, which clears the stored value, as the admin page's "Use
  default" does. The values are saved through `Tymeslot.AppSettings.update/1`,
  exactly as the admin settings page saves them, and the answer is `200`
  with the effective values as JSON, in the same vocabulary, and where each
  comes from (`env`, `db`, `config` or `default`), plus the PBKDF2 cost each
  ALTCHA difficulty issues:

      {"provider": "altcha", "booking": "on", "signup": "off",
       "source": {"provider": "db", "booking": "db", "signup": "config"},
       "costs": {"low": 2500, "standard": 5000, "high": 15000}}

  `cost` (an integer from 1 to 1000000) prices every ALTCHA difficulty at
  that cost, for timing the widget's solve in a browser at candidate costs.
  It changes the running node's application environment, not a stored
  setting, so it lasts until the server restarts or `cost=default` puts back
  the configured costs.

  With no parameters it changes nothing and only reports, so a caller can
  read the values first and put back afterwards exactly what it changed: a
  stored value as it was, and a value that was not stored by `default`.

  A setting an environment variable fixes answers `409` with the variable's
  name, so a run against a pinned server fails loudly instead of testing
  another provider than the one it asked for. Asking a pinned setting for
  the value it already has is not a conflict. Any other parameter, or a
  value outside the lists above, answers `400`. Those errors are
  `{"error": ...}`; a request from off loopback is refused earlier, by
  `TymeslotWeb.Plugs.EnsureLocalAccessPlug`, with `403` in
  `TymeslotWeb.ErrorJSON`'s shape (`{"errors": {"detail": "Forbidden"}}`).

  The route is compiled in only under `config :tymeslot, :dev_routes`, and
  only answers requests from loopback. A write on `GET` is acceptable for
  that reason alone.
  """
  use TymeslotWeb, :controller

  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings
  alias Tymeslot.AppSettings.Choices
  alias Tymeslot.Security.Captcha.Altcha

  @providers ~w(none recaptcha altcha)
  @switches [{"on", true}, {"off", false}]
  # Clears the stored value, so the setting falls back to config or default.
  @default {"default", nil}

  # Query parameter => {setting key, [{accepted value, stored value}]}
  @params %{
    "provider" => {:captcha_provider, Enum.map(@providers, &{&1, &1}) ++ [@default]},
    "booking" => {:captcha_booking_enabled, @switches ++ [@default]},
    "signup" => {:captcha_signup_enabled, @switches ++ [@default]}
  }

  @max_cost 1_000_000
  # Where the first override keeps the configured costs, for `cost=default` to
  # put back. Not `compile_env`: the code reloader compiles this module inside
  # the running node, whose environment may already carry an override.
  @configured_costs_key {__MODULE__, :configured_costs}

  @spec update(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def update(conn, params) do
    {cost_param, params} = Map.pop(params, "cost")

    with {:ok, costs} <- parse_cost(cost_param),
         {:ok, attrs} <- parse(params),
         :ok <- save(attrs) do
      put_costs(costs)
      json(conn, current())
    else
      {:error, {:bad_request, detail}} ->
        conn |> put_status(:bad_request) |> json(%{error: detail})

      {:error, {:pinned, key, var}} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "pinned", setting: key, env_var: var})

      {:error, reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: inspect(reason)})
    end
  end

  defp parse(params) do
    Enum.reduce_while(params, {:ok, %{}}, fn {name, value}, {:ok, attrs} ->
      with {key, accepted} <- Map.get(@params, name),
           {^value, stored} <- List.keyfind(accepted, value, 0) do
        {:cont, {:ok, Map.put(attrs, key, stored)}}
      else
        _unknown -> {:halt, {:error, {:bad_request, bad_param(name)}}}
      end
    end)
  end

  defp parse_cost(nil), do: {:ok, :unchanged}
  defp parse_cost("default"), do: {:ok, :configured}

  defp parse_cost(value) do
    case Integer.parse(value) do
      {cost, ""} when cost in 1..@max_cost ->
        {:ok, Map.new(Choices.altcha_difficulties(), &{&1, cost})}

      _invalid ->
        {:error, {:bad_request, "cost must be an integer from 1 to #{@max_cost}, or default"}}
    end
  end

  defp put_costs(:unchanged), do: :ok

  defp put_costs(:configured) do
    case :persistent_term.get(@configured_costs_key, :none) do
      :none ->
        :ok

      {:configured, costs} ->
        put_costs_env(costs)
        :persistent_term.erase(@configured_costs_key)
    end
  end

  # Check-then-put is not atomic: two first overrides arriving at once could
  # both save, the second saving the first's override as configured. Accepted:
  # this is a dev-only route whose caller (one timing script) is sequential.
  defp put_costs(costs) do
    if :persistent_term.get(@configured_costs_key, :none) == :none do
      configured = AppEnv.get_env(:tymeslot, Altcha, [])[:costs]
      :persistent_term.put(@configured_costs_key, {:configured, configured})
    end

    put_costs_env(costs)
  end

  defp put_costs_env(costs) do
    env = AppEnv.get_env(:tymeslot, Altcha, [])

    env =
      if costs, do: Keyword.put(env, :costs, costs), else: Keyword.delete(env, :costs)

    Application.put_env(:tymeslot, Altcha, env)
  end

  defp bad_param(name) do
    case Map.get(@params, name) do
      nil -> "unknown parameter #{inspect(name)}; known: #{Enum.join(Map.keys(@params), ", ")}"
      {_key, accepted} -> "#{name} must be one of #{Enum.map_join(accepted, ", ", &elem(&1, 0))}"
    end
  end

  defp save(attrs) do
    case drop_settled_pins(attrs) do
      none when map_size(none) == 0 ->
        :ok

      changes ->
        with {:ok, _settings} <- AppSettings.update(changes), do: :ok
    end
  end

  # A pinned setting asked for the value it already has needs no write, and
  # `AppSettings.update/1` would refuse one; only a different value conflicts.
  defp drop_settled_pins(attrs) do
    effective = AppSettings.effective_values()

    Map.reject(attrs, fn {key, value} ->
      %{env_var: var, value: current} = Map.fetch!(effective, key)
      var != nil and current == value
    end)
  end

  defp current do
    effective = AppSettings.effective_values()
    source = fn key -> Atom.to_string(effective[key].source) end

    %{
      provider: AppSettings.get(:captcha_provider),
      booking: switch(AppSettings.get(:captcha_booking_enabled)),
      signup: switch(AppSettings.get(:captcha_signup_enabled)),
      source: %{
        provider: source.(:captcha_provider),
        booking: source.(:captcha_booking_enabled),
        signup: source.(:captcha_signup_enabled)
      },
      costs: Map.new(Choices.altcha_difficulties(), &{&1, Altcha.cost(&1)})
    }
  end

  defp switch(true), do: "on"
  defp switch(_off), do: "off"
end
