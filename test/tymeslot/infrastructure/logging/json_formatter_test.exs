defmodule Tymeslot.Infrastructure.Logging.JsonFormatterTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  alias Tymeslot.Infrastructure.Logging.JsonFormatter

  test "a routine line carries the call site's metadata and none of Logger's own" do
    for level <- [:debug, :info, :notice] do
      assert %{"message" => "Synced", "severity" => severity, "metadata" => metadata} =
               format(level)

      assert severity == Atom.to_string(level)
      assert metadata == %{"user_id" => 7, "correlation_id" => "abc12345", "status" => 422}
    end
  end

  test "a line of warning or above also says where it was logged" do
    for level <- [:warning, :error, :critical] do
      assert %{"metadata" => metadata} = format(level)

      assert metadata == %{
               "user_id" => 7,
               "correlation_id" => "abc12345",
               "status" => 422,
               "file" => "lib/tymeslot/some_module.ex",
               "line" => 42
             }
    end
  end

  defp format(level) do
    {formatter, config} = JsonFormatter.new()

    %{level: level, msg: {:string, "Synced"}, meta: metadata()}
    |> formatter.format(config)
    |> IO.iodata_to_binary()
    |> Jason.decode!()
  end

  # As Logger builds it: what the call site passed, among what Logger adds.
  defp metadata do
    %{
      user_id: 7,
      correlation_id: "abc12345",
      status: 422,
      application: :tymeslot,
      domain: [:elixir],
      file: ~c"lib/tymeslot/some_module.ex",
      gl: self(),
      line: 42,
      mfa: {Tymeslot.SomeModule, :run, 1},
      pid: self(),
      time: 1_766_300_000_000_000
    }
  end
end
