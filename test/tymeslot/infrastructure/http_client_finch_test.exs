defmodule Tymeslot.Infrastructure.HTTPClientFinchTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import Tymeslot.ConfigTestHelpers

  @moduletag :infrastructure

  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Test.TelemetryCapture

  # config/test.exs sets :req_test_plug, so every other HTTP client test routes
  # through the `:plug` branch of `req_transport_option/0`. That leaves the
  # `:finch` branch — the only one production ever takes — with no coverage at
  # all, which is how a malformed or deprecated Req adapter option could ship
  # green. Clearing the plug here exercises the real transport.
  setup do
    without_scoped_config(:tymeslot, :req_test_plug)
  end

  # Nothing listens on port 1, so the connection is refused. Getting as far as a
  # transport error is the assertion: Req validates adapter options before it
  # opens a connection, so a malformed `:finch` option raises instead.
  @refused_url "http://127.0.0.1:1/probe"

  describe "production Finch transport" do
    test "Req accepts the adapter options and reaches the network layer" do
      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               HTTPClient.get(@refused_url)
    end

    test "adapter options use a form Req does not deprecate" do
      # Req signals deprecated adapter options with IO.warn/1 rather than by
      # failing, so the request above would still pass on `finch: name`. This
      # is what actually catches a regression to a superseded option shape.
      stderr = capture_io(:stderr, fn -> HTTPClient.get(@refused_url) end)

      refute stderr =~ "deprecated",
             "Req reported a deprecated adapter option: #{stderr}"
    end

    test "a pool timeout is passed without a deprecation warning, to the application's pool" do
      ref = TelemetryCapture.attach([[:finch, :request, :start]])

      stderr =
        capture_io(:stderr, fn ->
          assert {:error, %Req.TransportError{reason: :econnrefused}} =
                   HTTPClient.get(@refused_url, [], pool_timeout: 1_000)
        end)

      assert stderr == ""
      assert_received {[:finch, :request, :start], ^ref, _measurements, %{name: Tymeslot.Finch}}
    end

    for {name, options} <- [
          {"alone", []},
          {"with connection options", [connect_options: [timeout: 500]]}
        ] do
      test "a pool timeout bounds the checkout, #{name}" do
        # A suspended pool hands out no connection, so the request waits for as
        # long as it is allowed to: Finch's own default is five seconds.
        TelemetryCapture.attach_handler([[:finch, :queue, :start]], fn _event, _measures, meta ->
          :ok = :sys.suspend(meta.pool)
          on_exit(fn -> :sys.resume(meta.pool) end)
        end)

        started = System.monotonic_time(:millisecond)

        assert_raise RuntimeError, ~r/unable to provide a connection within the timeout/, fn ->
          HTTPClient.get("http://127.0.0.1:2/probe", [], [pool_timeout: 50] ++ unquote(options))
        end

        assert System.monotonic_time(:millisecond) - started < 4_000
      end
    end
  end

  describe "TLS key exchange" do
    for group <- [:secp256r1mlkem768, :secp384r1mlkem1024] do
      test "reaches a server that accepts only #{group}" do
        certs = FakeSmtpRelay.certificates()
        port = start_https_server(certs, unquote(group))

        assert {:ok, %{status: 200, body: "ok"}} =
                 HTTPClient.get("https://localhost:#{port}/", [],
                   connect_options: [transport_opts: [cacertfile: certs.cacertfile]]
                 )
      end
    end
  end

  # Answers one request over TLS 1.3, agreeing to `group` and no other.
  defp start_https_server(certs, group) do
    {:ok, listen} =
      :ssl.listen(0,
        mode: :binary,
        active: false,
        packet: :raw,
        ip: {127, 0, 0, 1},
        versions: [:"tlsv1.3"],
        supported_groups: [group],
        cert: certs.cert,
        key: certs.key,
        log_level: :none
      )

    {:ok, {_address, port}} = :ssl.sockname(listen)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :ssl.transport_accept(listen)

         with {:ok, tls} <- :ssl.handshake(socket),
              {:ok, _request} <- :ssl.recv(tls, 0) do
           :ssl.send(tls, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")
         end
       end}
    )

    port
  end
end
