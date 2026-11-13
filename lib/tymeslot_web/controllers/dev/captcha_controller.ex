defmodule TymeslotWeb.Dev.CaptchaController do
  @moduledoc """
  Dev-only switch for the bot-protection provider on a running dev server,
  at `GET /dev/captcha`, for browser test runs that walk the booking page
  under each provider in turn.

  Query parameters, each optional: `provider` (`none`, `recaptcha` or
  `altcha`), `booking` and `signup` (`on` or `off`). The values are saved
  through `Tymeslot.AppSettings.update/1`, exactly as the admin settings page
  saves them, and the answer is `200` with the effective values as JSON, in
  the same vocabulary (`{"provider": "altcha", "booking": "on", "signup":
  "off"}`). With no parameters it changes nothing and only reports, so a
  caller can read the values first and put them back afterwards.

  A setting an environment variable fixes answers `409` with the variable's
  name, so a run against a pinned server fails loudly instead of testing
  another provider than the one it asked for. Asking a pinned setting for
  the value it already has is not a conflict. Any other parameter, or a
  value outside the lists above, answers `400`.

  The route is compiled in only under `config :tymeslot, :dev_routes`, and
  only answers requests from loopback. A write on `GET` is acceptable for
  that reason alone.
  """
  use TymeslotWeb, :controller

  alias Tymeslot.AppSettings

  @providers ~w(none recaptcha altcha)
  @switches %{"on" => true, "off" => false}

  # Query parameter => {setting key, accepted values => stored value}
  @params %{
    "provider" => {:captcha_provider, Map.new(@providers, &{&1, &1})},
    "booking" => {:captcha_booking_enabled, @switches},
    "signup" => {:captcha_signup_enabled, @switches}
  }

  @spec update(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def update(conn, params) do
    with {:ok, attrs} <- parse(params),
         :ok <- save(attrs) do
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
           {:ok, stored} <- Map.fetch(accepted, value) do
        {:cont, {:ok, Map.put(attrs, key, stored)}}
      else
        _unknown -> {:halt, {:error, {:bad_request, bad_param(name)}}}
      end
    end)
  end

  defp bad_param(name) do
    case Map.get(@params, name) do
      nil -> "unknown parameter #{inspect(name)}; known: #{Enum.join(Map.keys(@params), ", ")}"
      {_key, accepted} -> "#{name} must be one of #{Enum.join(Map.keys(accepted), ", ")}"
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
    %{
      provider: AppSettings.get(:captcha_provider),
      booking: switch(AppSettings.get(:captcha_booking_enabled)),
      signup: switch(AppSettings.get(:captcha_signup_enabled))
    }
  end

  defp switch(true), do: "on"
  defp switch(_off), do: "off"
end
