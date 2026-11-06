defmodule Vuelos.VueloStore do
  use Agent

  alias Vuelos.Vuelo
  alias Alertas.Alerta

  # Estado: %{id => %Vuelo{}}
  def start_link(_opts) do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  # --- Escritura ---

  def put(%Vuelo{} = vuelo) do
    # No pisa una versión más nueva
    Agent.update(__MODULE__, &Map.update(&1, vuelo.id, vuelo, fn actual -> IASC.Version.newest(actual, vuelo) end))
  end

  def delete(id) do
    Agent.update(__MODULE__, &Map.delete(&1, id))
  end

  # --- Lectura ---

  def get(id), do: Agent.get(__MODULE__, &Map.get(&1, id))

  def all, do: Agent.get(__MODULE__, &Map.values/1)

  def by_route(origin, destination) do
    Agent.get(__MODULE__, fn flights ->
      flights
      |> Map.values()
      |> Enum.filter(&(&1.origin == origin and &1.destination == destination))
    end)
  end

  def with_active_offer do
    now = DateTime.utc_now()

    Agent.get(__MODULE__, fn flights ->
      flights
      |> Map.values()
      |> Enum.filter(fn f -> DateTime.compare(now, f.offer_expires_at) == :lt end)
    end)
  end

  # Vuelos que cumplen una alerta (misma ruta y coincide la fecha y/o el mes)
  def by_alerta(%Alerta{} = alerta),
    do: Enum.filter(all(), &Alerta.coincide?(alerta, &1))

  # --- Replicación ---

  def replicate(%Vuelo{} = vuelo),
    do: :rpc.multicall(Node.list(), __MODULE__, :put, [vuelo], 5_000)

  def delete_everywhere(id) do
    delete(id)
    :rpc.multicall(Node.list(), __MODULE__, :delete, [id], 5_000)
  end

  # --- Sincronización entre nodos ---

  def export, do: Agent.get(__MODULE__, & &1)

  def merge(remote) when is_map(remote) do
    Agent.update(__MODULE__, fn local ->
      Map.merge(local, remote, fn _id, l, r -> IASC.Version.newest(l, r) end)
    end)
  end
end
