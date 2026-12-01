defmodule Alertas.AlertaStore do
  use Agent

  alias Alertas.Alerta
  alias Vuelos.Vuelo
  alias IASC.NodeObserver

  # Estado: %{id => %Alerta{}}
  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  # --- Escritura local ---

  # No pisa una versión más nueva
  def put(%Alerta{} = alerta) do
    Agent.get_and_update(__MODULE__, fn alertas ->
      actual = Map.get(alertas, alerta.id)
      nuevo = if actual, do: IASC.Version.newest(actual, alerta), else: alerta
      {nuevo != actual, Map.put(alertas, alerta.id, nuevo)}
    end)
  end

  def delete(id), do: Agent.update(__MODULE__, &Map.delete(&1, id))

  # --- Lectura local ---

  def get(id) do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, &Map.get(&1, id))
  end
  def all do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, &Map.values/1)
  end

  def by_persona(persona), do: Enum.filter(all(), &(&1.persona == persona))

  def by_route(origin, destination),
    do: Enum.filter(all(), &(&1.origin == origin and &1.destination == destination))

  # Alertas que aplican a un vuelo (misma ruta y coincide la fecha y/o el mes)
  def by_vuelo(%Vuelo{} = vuelo),
    do: Enum.filter(all(), &Alerta.coincide?(&1, vuelo))

  # --- Replicación ---

  def replicate(%Alerta{} = alerta), do: IASC.Gossip.difundir(__MODULE__, alerta)

  def recibir(%Alerta{} = alerta) do
    if put(alerta), do: IASC.Gossip.difundir(__MODULE__, alerta)
    :ok
  end

  def delete_everywhere(id) do
    delete(id)
    :erpc.multicast(NodeObserver.app_nodes(), __MODULE__, :delete, [id])
  end

  # --- Sincronización de nodos nuevos ---

  def export do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, & &1)
  end

  def merge(remote) when is_map(remote),
    do:
      Agent.update(__MODULE__, fn local ->
        Map.merge(local, remote, fn _id, l, r -> IASC.Version.newest(l, r) end)
      end)
end
