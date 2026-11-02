defmodule Alertas.AlertaDynamicSupervisor do
  alias Alertas.{Alerta, AlertaStore}

  @doc "Al menos uno de `date` (DateTime) o `month` (1..12) tiene que ser distinto de nil."
  def create_alerta(id, date, month, origin, destination, persona) do
    with :ok <- Alerta.validar(date, month) do
      spec = {Alerta, {id, date, month, origin, destination, persona}}
      Horde.DynamicSupervisor.start_child(IASC.HordeSupervisor, spec)
    end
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
