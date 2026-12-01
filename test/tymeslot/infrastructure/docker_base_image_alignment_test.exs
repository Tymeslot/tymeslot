defmodule Tymeslot.Infrastructure.DockerBaseImageAlignmentTest do
  @moduledoc """
  The Core images run on the same dated Debian snapshot their builder is built
  on.

  The release bundles its own ERTS, whose crypto NIF is linked against the
  builder's OpenSSL, so the runtime stage must find the same libraries. A
  floating `debian:trixie-slim` lets two builds of one tag ship different base
  layers, and lets the runtime drift from the builder whenever the Elixir/OTP
  image is bumped without it.
  """

  use ExUnit.Case, async: true

  @moduletag :infrastructure

  @root Path.expand("../../..", __DIR__)

  for dockerfile <- ~w(Dockerfile.docker Dockerfile.railway) do
    test "#{dockerfile} runs on the builder's Debian snapshot" do
      contents = File.read!(Path.join(@root, unquote(dockerfile)))
      expected = "debian:#{builder_snapshot(contents)}-slim"

      assert debian_bases(contents) == [expected],
             "#{unquote(dockerfile)} runs on #{inspect(debian_bases(contents))}, but its " <>
               "builder is built on #{expected}. Pin the runtime stage to that tag."
    end
  end

  # The `<release>-<yyyymmdd>` Debian snapshot in the `hexpm/elixir` builder tag.
  defp builder_snapshot(dockerfile) do
    [_line, snapshot] =
      Regex.run(~r/^FROM\s+hexpm\/elixir:\S+-debian-(\w+-\d{8})-slim\s/m, dockerfile)

    snapshot
  end

  defp debian_bases(dockerfile) do
    ~r/^FROM\s+(debian:\S+)/m
    |> Regex.scan(dockerfile, capture: :all_but_first)
    |> List.flatten()
  end
end
