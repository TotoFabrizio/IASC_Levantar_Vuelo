defmodule Alertas.AlertaStore do
  use Agent

  alias Alertas.Alerta
  alias Vuelos.Vuelo

  # Estado: %{id => %Alerta{}}
  def start_link(_opts), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  # --- Escritura local ---

  # No pisa una versión más nueva
  def put(%Alerta{} = alerta),
    do:
      Agent.update(
        __MODULE__,
        &Map.update(&1, alerta.id, alerta, fn actual -> IASC.Version.newest(actual, alerta) end)
      )
  def delete(id), do: Agent.update(__MODULE__, &Map.delete(&1, id))

  # --- Lectura local ---

  def get(id), do: Agent.get(__MODULE__, &Map.get(&1, id))
  def all, do: Agent.get(__MODULE__, &Map.values/1)

  def by_persona(persona), do: Enum.filter(all(), &(&1.persona == persona))

  def by_route(origin, destination),
    do: Enum.filter(all(), &(&1.origin == origin and &1.destination == destination))

  # Alertas que aplican a un vuelo (misma ruta y coincide la fecha y/o el mes)
  def by_vuelo(%Vuelo{} = vuelo),
    do: Enum.filter(all(), &Alerta.coincide?(&1, vuelo))

  # --- Replicación ---

  def replicate(%Alerta{} = alerta),
    do: :rpc.multicall(Node.list(), __MODULE__, :put, [alerta], 5_000)

  def delete_everywhere(id) do
    delete(id)
    :rpc.multicall(Node.list(), __MODULE__, :delete, [id], 5_000)
  end

  # --- Sincronización de nodos nuevos ---

  def export, do: Agent.get(__MODULE__, & &1)

  def merge(remote) when is_map(remote),
    do:
      Agent.update(__MODULE__, fn local ->
        Map.merge(local, remote, fn _id, l, r -> IASC.Version.newest(l, r) end)
      end)
end
