defmodule Alertas.Sync do
  use GenServer
  require Logger

  alias Alertas.AlertaStore
  alias Alertas.Alerta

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
    case traer_estado(node) do
      {:ok, remote_state} ->
        AlertaStore.merge(remote_state)
        refresh_local(remote_state)
        Logger.info("Sincronizado desde #{node}")

      :error ->
        # El nodo remoto puede estar todavía arrancando (su store aún no existe): reintentar
        if attempt < @max_retries,
          do: Process.send_after(self(), {:sync_from, node, attempt + 1}, @retry_ms),
          else: Logger.warning("No se pudo sincronizar desde #{node}")
    end

    {:noreply, state}
  end

  # :erpc.call/5 lanza un *exit* (no una excepción) si la función remota hace exit,
  # por ejemplo con :noproc cuando el store remoto todavía no arrancó. `rescue` no lo
  # captura, hace falta `catch`.
  defp traer_estado(node) do
    case :erpc.call(node, AlertaStore, :export, [], 5_000) do
      remote_state when is_map(remote_state) -> {:ok, remote_state}
      _ -> :error
    end
  catch
    _kind, _reason -> :error
  end

  # Los procesos de este nodo que tengan datos recién mergeados adoptan la versión ganadora
  defp refresh_local(remote_state) do
    for {id, _} <- remote_state do
      case Alerta.whereis(id) do
        pid when is_pid(pid) and node(pid) == node() -> Alerta.refresh(pid)
        _ -> :ok
      end
    end
  end
end
