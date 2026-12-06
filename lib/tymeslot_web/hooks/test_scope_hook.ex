defmodule TymeslotWeb.Hooks.TestScopeHook do
  @moduledoc """
  Makes a LiveView driven by a browser test work for that test, in the sense of
  `Tymeslot.ProcessScope`.

  The endpoint, not the test, starts a browser test's LiveViews, so nothing in
  their `$callers` leads back to the test: without this hook they would see
  none of the rate-limit buckets, frozen clock or scoped config the test sets
  up. The browser sends the test's Ecto sandbox metadata as its user agent,
  and that metadata names the test process as the sandbox owner. On a
  connected mount the hook appends the owner to the LiveView's `$callers`, so
  the LiveView and every task it starts share the test's scope.

  `TymeslotWeb.live_view/0` adds the hook only when `:process_scoped_test_state`
  is set, which only `config/test.exs` does.
  """

  import Phoenix.LiveView, only: [connected?: 1, get_connect_info: 2]

  alias Phoenix.Ecto.SQL.Sandbox

  @doc "Joins the connected LiveView to the scope of the test driving the browser, if any."
  @spec on_mount(atom(), map(), map(), Phoenix.LiveView.Socket.t()) ::
          {:cont, Phoenix.LiveView.Socket.t()}
  def on_mount(:default, _params, _session, socket) do
    if connected?(socket), do: join(get_connect_info(socket, :user_agent))
    {:cont, socket}
  end

  # The channel process is kept across live navigation, so a later mount finds
  # the owner already there.
  defp join(user_agent) do
    case Sandbox.decode_metadata(user_agent) do
      %{owner: owner} when is_pid(owner) ->
        callers = Process.get(:"$callers", [])
        if owner not in callers, do: Process.put(:"$callers", callers ++ [owner])

      _none ->
        :ok
    end
  end
end
