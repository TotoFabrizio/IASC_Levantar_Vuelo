defmodule Alertas.AlertaDynamicSupervisor do
  alias Alertas.{Alerta, AlertaStore}

  def create_alerta(id, month, origin, destination, persona) do
    spec = {Alerta, {id, month, origin, destination, persona}}
    Horde.DynamicSupervisor.start_child(IASC.HordeSupervisor, spec)
  end

  def delete_alerta(id) do
    case Horde.Registry.lookup(IASC.HordeRegistry, {:alerta, id}) do
      [{pid, _}] ->
        result = Horde.DynamicSupervisor.terminate_child(IASC.HordeSupervisor, pid)
        AlertaStore.delete_everywhere(id)
        result

      [] ->
        {:error, :not_found}
    end
  end
end
