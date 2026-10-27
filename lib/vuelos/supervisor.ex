defmodule Vuelos.VueloDynamicSupervisor do
  alias Vuelos.{Vuelo, VueloStore}

  def create_vuelo(id, aircraft_type, origin, destination, departure_at, offer_expires_at) do
    spec = {Vuelo, {id, aircraft_type, origin, destination, departure_at, offer_expires_at}}
    Horde.DynamicSupervisor.start_child(IASC.HordeSupervisor, spec)
  end

  def delete_vuelo(id) do
    case Horde.Registry.lookup(IASC.HordeRegistry, {:vuelo, id}) do
      [{pid, _}] ->
        result = Horde.DynamicSupervisor.terminate_child(IASC.HordeSupervisor, pid)
        VueloStore.delete_everywhere(id)
        result

      [] ->
        {:error, :not_found}
    end
  end
end
