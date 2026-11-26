defmodule Atavachron.AdmissionTest do
  # Named processes, so these run serially. Crashes are deliberate: keep the
  # crash reports out of the output.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Atavachron.Admission

  @admission :admission_test

  defmodule Runner do
    @moduledoc false
    # A stand-in attempt: says it started, then waits for the test's orders.
    def child_spec(job), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [job]}}

    def start_link(job), do: {:ok, spawn_link(fn -> run(job) end)}

    defp run(job) do
      send(job.test, {:started, job.id, job.try, self()})

      receive do
        :finish -> :ok
        :crash -> exit(:crash)
      end
    end
  end

  setup do
    test = self()

    start_supervised!(
      {Admission.Supervisor,
       sup_name: :admission_test_sup,
       name: @admission,
       attempt_sup: :admission_test_attempts,
       runner: Runner,
       cleaner: fn _worker -> :ok end,
       limit: 2,
       workers: ~w(w1 w2 w3),
       max_tries: 2,
       notify: fn event -> send(test, {:event, event}) end}
    )

    :ok
  end

  defp job(id, extra \\ %{}), do: Map.merge(%{id: id, test: self()}, extra)

  test "admits up to the limit and queues the rest" do
    for id <- ~w(a b c), do: :ok = Admission.enqueue(@admission, job(id))

    assert_receive {:started, "a", 1, pa}
    assert_receive {:started, "b", 1, _pb}
    refute_receive {:started, "c", _, _}, 50
    assert %{limit: 2, queued: ["c"], running: [_, _]} = Admission.snapshot(@admission)

    send(pa, :finish)
    assert_receive {:event, {:finished, "a"}}
    assert_receive {:started, "c", 1, _pc}
  end

  test "lowering the limit drains: running attempts finish, nothing new starts" do
    for id <- ~w(a b c), do: :ok = Admission.enqueue(@admission, job(id))
    assert_receive {:started, "a", 1, pa}
    assert_receive {:started, "b", 1, pb}

    :ok = Admission.set_limit(@admission, 0)
    assert Process.alive?(pa) and Process.alive?(pb)

    send(pa, :finish)
    send(pb, :finish)
    assert_receive {:event, {:finished, "a"}}
    assert_receive {:event, {:finished, "b"}}
    refute_receive {:started, "c", _, _}, 50

    :ok = Admission.set_limit(@admission, 1)
    assert_receive {:started, "c", 1, _pc}
  end

  test "a crashed attempt is retried first in line, then fails after max_tries" do
    :ok = Admission.set_limit(@admission, 1)
    for id <- ~w(a b), do: :ok = Admission.enqueue(@admission, job(id))

    assert_receive {:started, "a", 1, pa}
    _ = :sys.get_state(@admission)
    send(pa, :crash)
    assert_receive {:event, {:retrying, "a", 2, "crash"}}
    assert_receive {:started, "a", 2, pa2}

    _ = :sys.get_state(@admission)
    send(pa2, :crash)
    assert_receive {:event, {:failed, "a", "crash"}}
    assert_receive {:started, "b", 1, _pb}
  end

  test "the chaos button kills a running attempt, which is then retried" do
    :ok = Admission.enqueue(@admission, job("a"))
    assert_receive {:started, "a", 1, pa}
    ref = Process.monitor(pa)

    assert {:ok, "a"} = Admission.chaos(@admission)
    assert_receive {:DOWN, ^ref, :process, ^pa, :chaos}
    assert_receive {:started, "a", 2, _pa2}
  end

  test "a user kill stops an attempt for good" do
    :ok = Admission.enqueue(@admission, job("a"))
    assert_receive {:started, "a", 1, _pa}

    :ok = Admission.kill(@admission, "a")
    assert_receive {:event, {:killed, "a"}}
    refute_receive {:started, "a", 2, _}, 50
  end

  test "a queued attempt can be killed before it starts" do
    :ok = Admission.set_limit(@admission, 0)
    :ok = Admission.enqueue(@admission, job("a"))
    :ok = Admission.kill(@admission, "a")
    assert_receive {:event, {:killed, "a"}}

    :ok = Admission.set_limit(@admission, 1)
    refute_receive {:started, "a", _, _}, 50
  end

  test "an attempt that runs too long is killed and not retried" do
    :ok = Admission.enqueue(@admission, job("a", %{timeout: 50}))
    assert_receive {:started, "a", 1, _pa}
    assert_receive {:event, {:timed_out, "a"}}, 1_000
    refute_receive {:started, "a", 2, _}, 100
  end

  test "attempts never outlive the controller" do
    :ok = Admission.enqueue(@admission, job("a"))
    assert_receive {:started, "a", 1, pa}
    ref = Process.monitor(pa)

    Process.exit(Process.whereis(@admission), :kill)
    assert_receive {:DOWN, ^ref, :process, ^pa, _reason}
  end

  test "the same job can't be queued twice" do
    :ok = Admission.set_limit(@admission, 0)
    :ok = Admission.enqueue(@admission, job("a"))
    assert {:error, :duplicate} = Admission.enqueue(@admission, job("a"))
  end
end
