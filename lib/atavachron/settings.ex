defmodule Atavachron.Settings do
  @moduledoc """
  The live settings, today just the concurrency limit. They are persisted in
  SQLite and owned by this process, which sits in its own supervision branch:
  nothing that happens to attempts or to the controller can reset them.

  Settings never waits on the controller: it persists the change, then tells
  the controller with a cast. The controller reads the limit from here when it
  starts, so a change made while it's down still takes effect, and the two
  can't deadlock.
  """
  use GenServer

  alias Atavachron.Records.Setting
  alias Atavachron.Repo

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec limit(GenServer.server()) :: non_neg_integer()
  def limit(server \\ __MODULE__), do: GenServer.call(server, :limit)

  @spec set_limit(GenServer.server(), integer()) :: :ok | {:error, Ecto.Changeset.t()}
  def set_limit(server \\ __MODULE__, limit), do: GenServer.call(server, {:set_limit, limit})

  @impl true
  def init(opts) do
    setting = Repo.one(Setting) || Repo.insert!(%Setting{})
    {:ok, %{setting: setting, admission: Keyword.get(opts, :admission, Atavachron.Admission)}}
  end

  @impl true
  def handle_call(:limit, _from, s), do: {:reply, s.setting.concurrency_limit, s}

  def handle_call({:set_limit, limit}, _from, s) do
    case s.setting |> Setting.changeset(%{concurrency_limit: limit}) |> Repo.update() do
      {:ok, setting} ->
        Atavachron.Admission.cast_limit(s.admission, setting.concurrency_limit)
        {:reply, :ok, %{s | setting: setting}}

      {:error, changeset} ->
        {:reply, {:error, changeset}, s}
    end
  end
end
