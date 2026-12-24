defmodule Tymeslot.Emails.RefusedRecipientTest do
  @moduledoc """
  One address the mail provider refuses must not hold up everybody else's
  email, which all leaves through one circuit breaker. Email jobs run through
  the real mail adapters, against a scripted provider API or SMTP relay.
  """

  # async: false: the mailer's adapter and HTTP client are global
  # configuration, and the email circuit breaker is shared.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :mailer
  @moduletag :integration
  @moduletag sync: [:app_env, :breaker]

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Infrastructure.CircuitBreaker
  alias Tymeslot.Infrastructure.CircuitBreakerSupervisor
  alias Tymeslot.Mailer.SMTPConfig
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Workers.EmailWorker

  @refused "refused@example.com"

  @adapters %{
    sendgrid: [adapter: Swoosh.Adapters.Sendgrid, api_key: "key"],
    mailgun: [adapter: Swoosh.Adapters.Mailgun, api_key: "key", domain: "mg.example.com"],
    ahasend: [adapter: Swoosh.Adapters.AhaSend, api_key: "key", account_id: "account"]
  }

  defmodule ProviderApi do
    @moduledoc false
    @behaviour Swoosh.ApiClient

    @impl Swoosh.ApiClient
    def init, do: :ok

    # Answers with `:refused_recipient_reply` for the refused address, and
    # accepts the rest with a body every adapter reads.
    @impl Swoosh.ApiClient
    def post(_url, _headers, _body, %{to: [{_name, address}]}) do
      if address == "refused@example.com" do
        {status, body} = Application.fetch_env!(:tymeslot, :refused_recipient_reply)
        {:ok, status, [], Jason.encode!(body)}
      else
        send(Application.fetch_env!(:tymeslot, :refused_recipient_test), {:accepted, address})
        {:ok, 200, [], ~s({"id":"message"})}
      end
    end
  end

  setup do
    setup_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    setup_config(:tymeslot, :refused_recipient_test, self())
    setup_config(:swoosh, :api_client, ProviderApi)

    breaker = CircuitBreakerSupervisor.email_breaker_name()
    CircuitBreaker.reset(breaker)
    on_exit(fn -> CircuitBreaker.reset(breaker) end)

    %{breaker: breaker, job: job_for(@refused), other_job: job_for("other@example.net")}
  end

  for {provider, reply} <- [
        sendgrid:
          {400,
           %{
             "errors" => [
               %{
                 "message" => "Does not contain a valid address.",
                 "field" => "personalizations.0.to.0.email",
                 "help" => nil
               }
             ]
           }},
        mailgun:
          {400,
           %{"message" => "'to' parameter is not a valid address. please check documentation"}},
        ahasend:
          {400,
           %{
             "message" =>
               "refused@example.com: the message could not be rendered: unknown function: nosuch"
           }}
      ] do
    test "an address #{provider} refuses is retried while other email goes out", context do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[unquote(provider)])
      setup_config(:tymeslot, :refused_recipient_reply, unquote(Macro.escape(reply)))

      for attempt <- 1..4, do: assert({:error, _reason} = run(context.job, attempt))

      assert :ok = run(context.other_job, 1)
      assert_received {:accepted, "other@example.net"}
    end

    test "a sender #{provider} refuses holds email back, as every message would meet it",
         context do
      setup_config(:tymeslot, Tymeslot.Mailer, @adapters[unquote(provider)])

      setup_config(:tymeslot, :refused_recipient_reply, {
        400,
        %{
          "message" => "'from' parameter is not a valid address",
          "errors" => [%{"message" => "Not a valid address.", "field" => "from.email"}]
        }
      })

      for attempt <- 1..3, do: assert({:error, _reason} = run(context.job, attempt))

      assert {:snooze, _seconds} = run(context.other_job, 1)
      refute_received {:accepted, _address}
    end
  end

  test "an unknown user an SMTP relay names without a status does not hold up other email",
       context do
    use_relay("550 No such user here")

    for attempt <- 1..4, do: assert({:error, _reason} = run(context.job, attempt))

    assert :ok = run(context.other_job, 1)
  end

  test "a mailbox an SMTP relay puts off is waited for while other email goes out", context do
    use_relay("452 4.2.2 Mailbox full")

    for snoozed <- 0..3 do
      assert {:snooze, _seconds} = run(%{context.job | meta: %{"snoozed" => snoozed}}, 1)
    end

    assert CircuitBreaker.status(context.breaker).failure_count == 0
    assert :ok = run(context.other_job, 1)
    assert_received {:smtp_relay, {:message, _data}}
  end

  test "a full mailbox an SMTP relay refuses outright does not hold up other email", context do
    use_relay("552 5.2.2 Mailbox full")

    for attempt <- 1..4, do: assert({:error, _reason} = run(context.job, attempt))

    assert :ok = run(context.other_job, 1)
  end

  # Greylisting and sender policy share 4.7.1, and a relay closing down says 421.
  for reply <- ["451 4.7.1 Try again later", "421 4.2.1 Service shutting down"] do
    test "a relay answering #{reply} still opens the breaker", context do
      use_relay(unquote(reply))

      for attempt <- 1..3, do: assert({:error, _reason} = run(context.job, attempt))

      assert CircuitBreaker.status(context.breaker).status == :open
      assert {:snooze, _seconds} = run(context.other_job, 1)
    end
  end

  defp use_relay(refusal) do
    relay = FakeSmtpRelay.start(rcpt_replies: %{@refused => refusal})

    setup_config(
      :tymeslot,
      Tymeslot.Mailer,
      SMTPConfig.build(host: "localhost", port: relay.port, username: "user", password: "pass")
    )
  end

  defp job_for(address) do
    user = insert(:user, email: address)

    %{"action" => "send_no_password_to_reset", "user_id" => user.id}
    |> EmailWorker.new()
    |> Oban.insert!()
  end

  defp run(job, attempt) do
    capture_log(fn -> send(self(), {:result, EmailWorker.perform(%{job | attempt: attempt})}) end)
    assert_received {:result, result}
    result
  end
end
