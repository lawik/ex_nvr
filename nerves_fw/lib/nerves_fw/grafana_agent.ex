defmodule ExNVR.Nerves.GrafanaAgent do
  @moduledoc """
  Start grafana agent as a port.
  """

  use GenServer

  require Logger

  alias __MODULE__.ConfigRenderer
  alias Nerves.Runtime

  @github_release_url "https://github.com/grafana/agent/releases/download/v0.44.2/grafana-agent-linux-arm64.zip"

  # SHA-256 of grafana-agent-linux-arm64 in that release. A power cut can
  # leave a binary that is partly zeros; it then crashes at every boot. The
  # binary is checked before it is started and fetched again if it is not
  # this one.
  @agent_sha256 "201a6f7d7e5f83c92ab6692862c8140347434f206658ff1c47b9984f6ae5f1e6"

  @default_config [
    config_dir: "/data/grafana_agent",
    wal_directory: "/data/grafana_agent",
    prom_url: "http://localhost:9090",
    loki_url: "http://localhost:3000"
  ]

  def start_link(config) do
    GenServer.start_link(__MODULE__, config, name: __MODULE__)
  end

  def reconfigure(new_config) do
    GenServer.cast(__MODULE__, {:reconfigure, new_config})
  end

  @impl true
  def init(config) do
    config = Keyword.merge(@default_config, config)
    config_dir = config[:config_dir]
    config_file = Path.join(config_dir, "agent.yml")

    state = %{config_dir: config_dir, pid: nil}

    if not File.exists?(config_dir) do
      File.mkdir!(config_dir)
    end

    if not File.exists?(config_file) do
      ConfigRenderer.generate_config_file(Map.new(config), config_dir)
    end

    # Configure logging for devices that are
    # already configured. This will be deleted
    # in the next version (v0.23.0)
    configure_logging(state)

    {:ok, state, {:continue, :check_agent}}
  end

  @impl true
  def handle_continue(:check_agent, state) do
    agent = Path.join(state.config_dir, "grafana-agent")

    if File.regular?(agent) and sha256_file(agent) == @agent_sha256 do
      {:noreply, start_grafana_agent(state)}
    else
      if File.exists?(agent), do: Logger.warning("grafana-agent is damaged, downloading it again")
      File.rm(agent)
      Process.send_after(self(), :download, to_timeout(second: 5))
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:reconfigure, new_config}, state) do
    config = Keyword.merge(@default_config, new_config)
    ConfigRenderer.generate_config_file(Map.new(config), config[:config_dir])

    case state.pid do
      nil ->
        {:noreply, state}

      pid ->
        Process.exit(pid, :normal)
        {:noreply, start_grafana_agent(state)}
    end
  end

  @impl true
  def handle_info(:download, state) do
    Logger.info("Download grafana agent...")
    tmp_path = Path.join(System.tmp_dir!(), "grafana-agent.zip")

    %{status: 200} = Req.get!(@github_release_url, into: File.stream!(tmp_path))

    Logger.info("Unzip grafana agent zip file...")
    {:ok, [grafana_agent]} = :zip.unzip(to_charlist(tmp_path), cwd: to_charlist(state.config_dir))
    grafana_agent = List.to_string(grafana_agent)

    if sha256_file(grafana_agent) != @agent_sha256,
      do: raise("downloaded grafana-agent does not match its SHA-256")

    # On the card before the rename: otherwise a cut can leave the new name
    # on a file whose data never got written.
    {:ok, fd} = :file.open(grafana_agent, [:read, :raw])
    :ok = :file.sync(fd)
    :ok = :file.close(fd)
    File.rename!(grafana_agent, Path.join(state.config_dir, "grafana-agent"))

    File.rm!(tmp_path)

    {:noreply, start_grafana_agent(state)}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp sha256_file(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp start_grafana_agent(%{config_dir: config_dir} = state) do
    {:ok, pid} =
      MuonTrap.Daemon.start_link(
        Path.join(config_dir, "grafana-agent"),
        ["-config.file", Path.join(config_dir, "agent.yml")],
        log_output: :info,
        stderr_to_stdout: true
      )

    %{state | pid: pid}
  end

  defp configure_logging(state) do
    config_file = Path.join(state.config_dir, "agent.yml")
    loki_config = loki_config()

    if loki_config != [] do
      ConfigRenderer.generate_log_config(loki_config, config_file)
    end
  end

  defp loki_config do
    kit_id = Runtime.KV.get("nerves_evercam_id")
    config = Application.get_env(:ex_nvr_fw, :loki, [])

    cond do
      kit_id == "" or is_nil(kit_id) ->
        []

      config == [] ->
        []

      true ->
        [
          loki_url: config[:url],
          loki_username: config[:username],
          loki_password: config[:password],
          kit_id: kit_id
        ]
    end
  end
end
