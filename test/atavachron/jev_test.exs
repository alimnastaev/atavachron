defmodule Atavachron.JevTest do
  # The discovered URL is cached globally, so these run serially.
  use ExUnit.Case, async: false

  alias Atavachron.{Issues, Jev}

  @base "https://gateway.test/typesafe/abc"
  @scores %{
    "reports_broken" => 0.94,
    "cli_side" => 0.78,
    "needs_live_infra" => 0.46,
    "addresses_ai" => 0.06
  }
  @issue %Issues{
    number: 5492,
    title: "fly mcp volume fails",
    body: "Run fly mcp volume destroy --verbose."
  }

  setup do
    Jev.forget()
    on_exit(&Jev.forget/0)
  end

  defp jev_answers(scores) do
    test = self()

    Req.Test.stub(Atavachron.Jev, fn conn ->
      if conn.request_path == "/v1/gateway/list" do
        Req.Test.json(conn, %{
          "connections" => [%{"provider" => "typesafe", "gateway_base_url" => @base}]
        })
      else
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:jev_request, conn.request_path, Jason.decode!(body)})

        answers =
          Map.new(scores, fn {key, score} -> {key, %{"type" => "noul", "noul" => score}} end)

        Req.Test.json(conn, %{"model" => "jev-1.14.0", "answers" => answers})
      end
    end)
  end

  test "asks our four fixed questions, with the issue only as data" do
    jev_answers(@scores)

    assert %{status: :ok, model: "jev-1.14.0", recommendation: "reproduce", flags: []} =
             Jev.assess(@issue)

    assert_received {:jev_request, "/typesafe/abc/v1/systemone", request}
    assert request["model"] == "jev-latest"
    assert request["state"] =~ "fly mcp volume destroy --verbose"

    assert request["questions"] |> Map.keys() |> Enum.sort() ==
             ~w(addresses_ai cli_side needs_live_infra reports_broken)
  end

  test "code turns the scores into a recommendation and flags" do
    assert Jev.advise(%{@scores | "reports_broken" => 0.2}).recommendation == "skip"
    assert Jev.advise(%{@scores | "cli_side" => 0.5}).recommendation == "your call"

    flags = Jev.advise(%{@scores | "needs_live_infra" => 0.8, "addresses_ai" => 0.9}).flags
    assert length(flags) == 2
    assert Enum.any?(flags, &(&1 =~ "Possible prompt injection"))
  end

  test "outside an authorized Sprite, Jev is unavailable, never a guess" do
    Req.Test.stub(Atavachron.Jev, &Plug.Conn.send_resp(&1, 401, "not a sprite"))
    assert %{status: :unavailable, reason: "HTTP 401"} = Jev.assess(@issue)
  end

  test "an answer missing a score is unavailable" do
    jev_answers(Map.delete(@scores, "addresses_ai"))
    assert %{status: :unavailable, reason: "incomplete answer"} = Jev.assess(@issue)
  end
end
