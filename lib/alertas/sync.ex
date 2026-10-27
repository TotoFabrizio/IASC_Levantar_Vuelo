defmodule Alertas.Sync do
  use GenServer
  require Logger

  alias Alertas.AlertaStore

  @retry_ms 1_000
  @max_retries 5

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :net_kernel.monitor_nodes(true)

    # Por si ya había nodos conectados antes de que este proceso arrancara
    Enum.each(Node.list(), &send(self(), {:sync_from, &1, 0}))

    {:ok, %{}}
  end

  @impl true
  def handle_info({:nodeup, node}, state) do
    Logger.info("Nodo conectado: #{node}")
    send(self(), {:sync_from, node, 0})
    {:noreply, state}
  end

  def handle_info({:nodedown, node}, state) do
    Logger.info("Nodo desconectado: #{node}")
    {:noreply, state}
  end

  def handle_info({:sync_from, node, attempt}, state) do
    case :erpc.call(node, AlertaStore, :export, [], 5_000) do
      remote_state when is_map(remote_state) ->
        AlertaStore.merge(remote_state)
        Logger.info("Sincronizado desde #{node}")
    end

    {:noreply, state}
  rescue
    _ ->
      # El LinkStore remoto puede no estar levantado todavía: reintentar
      if attempt < @max_retries,
        do: Process.send_after(self(), {:sync_from, node, attempt + 1}, @retry_ms),
        else: Logger.warning("No se pudo sincronizar desde #{node}")

      {:noreply, state}
  end
end
