defmodule Alertas.Alerta do
  use GenServer
  require Logger

  alias Alertas.AlertaStore

  @enforce_keys [:id, :month, :origin, :destination, :persona]
  defstruct [:id, :month, :origin, :destination, :persona]

  def via(id), do: {:via, Horde.Registry, {IASC.HordeRegistry, {:alerta, id}}}

  def child_spec({id, _month, _origin, _destination, _persona} = datos) do
    %{
      id: {:alerta, id},
      start: {__MODULE__, :start_link, [datos]},
      type: :worker,
      restart: :transient
    }
  end

  def start_link({id, _month, _origin, _destination, _persona} = datos) do
    GenServer.start_link(__MODULE__, datos, name: via(id))
  end

  # --- API cliente ---

  def get(id), do: GenServer.call(via(id), :get)

  # --- Callbacks ---

  @impl true
  def init({id, month, origin, destination, persona}) do
    Process.flag(:trap_exit, true)
    Logger.info("Process created... Alerta: #{id}")

    # Si el proceso fue reiniciado en este nodo, recupera el estado guardado
    state =
      AlertaStore.get(id) ||
        %__MODULE__{
          id: id,
          month: month,
          origin: origin,
          destination: destination,
          persona: persona
        }

    AlertaStore.put(state)
    {:ok, state, {:continue, :replicate}}
  end

  @impl true
  def handle_continue(:replicate, state) do
    AlertaStore.replicate(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}

  def whereis(id) do
  case Horde.Registry.lookup(IASC.HordeRegistry, {:alerta, id}) do
    [{pid, _}] -> pid
    [] -> nil
  end
end
end
