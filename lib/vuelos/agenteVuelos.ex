defmodule Vuelos.VueloStore do
  use Agent

  alias Vuelos.Vuelo
  alias Alertas.Alerta
  alias IASC.NodeObserver

  # Estado: %{id => %Vuelo{}}
  def start_link(_opts) do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  # --- Escritura ---

  def put(%Vuelo{} = vuelo) do
    Agent.get_and_update(__MODULE__, fn vuelos ->
      actual = Map.get(vuelos, vuelo.id)
      nuevo = if actual, do: IASC.Version.newest(actual, vuelo), else: vuelo
      {nuevo != actual, Map.put(vuelos, vuelo.id, nuevo)}
    end)
  end

  def delete(id) do
    Agent.update(__MODULE__, &Map.delete(&1, id))
  end

  # --- Lectura ---

  def get(id) do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, &Map.get(&1, id))
  end

  def all do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, &Map.values/1)
  end

  def by_route(origin, destination) do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, fn flights ->
      flights
      |> Map.values()
      |> Enum.filter(&(&1.origin == origin and &1.destination == destination))
    end)
  end

  def with_active_offer do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, fn flights ->
      flights
      |> Map.values()
      |> Enum.filter(fn f -> f.estado == :abierto end)
    end)
  end

  # Vuelos que cumplen una alerta (misma ruta y coincide la fecha y/o el mes)
  def by_alerta(%Alerta{} = alerta) do
    Enum.filter(with_active_offer(), &Alerta.coincide?(alerta, &1))
  end
  # --- Replicación ---

  def replicate(%Vuelo{} = vuelo), do: IASC.Gossip.difundir(__MODULE__, vuelo)

  def recibir(%Vuelo{} = vuelo) do
    if put(vuelo), do: IASC.Gossip.difundir(__MODULE__, vuelo)
    :ok
  end

  def delete_everywhere(id) do
    delete(id)
    :erpc.multicast(NodeObserver.app_nodes(), __MODULE__, :delete, [id])
  end

  # --- Sincronización entre nodos ---

  def export do
    IASC.Monitor.evento(:consultas)
    Agent.get(__MODULE__, & &1)
  end

  def merge(remote) when is_map(remote) do
    Agent.update(__MODULE__, fn local ->
      Map.merge(local, remote, fn _id, l, r -> IASC.Version.newest(l, r) end)
    end)
  end
end
