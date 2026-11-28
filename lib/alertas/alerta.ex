defmodule Alertas.Alerta do
  use GenServer
  require Logger

  alias Notificador.Notificador
  alias Alertas.AlertaStore

  # `date` (DateTime) y `month` (1..12) son opcionales por separado, pero al menos uno es obligatorio.
  @enforce_keys [:id, :origin, :destination, :persona]
  defstruct [:id, :date, :month, :origin, :destination, :persona, :updated_at, :origin_node]

  @doc "ID aleatorio, único entre nodos y reinicios"
  def new_id, do: :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)

  def via(id), do: {:via, Horde.Registry, {IASC.HordeRegistry, {:alerta, id}}}

  def child_spec({id, _date, _month, _origin, _destination, _persona} = datos) do
    %{
      id: {:alerta, id},
      start: {__MODULE__, :start_link, [datos]},
      type: :worker,
      restart: :transient
    }
  end

  def start_link({id, _date, _month, _origin, _destination, _persona} = datos) do
    GenServer.start_link(__MODULE__, datos, name: via(id))
  end

  # --- Validación ---

  @doc "Requiere al menos `date` o `month` (pueden venir ambos)."
  def validar(nil, nil), do: {:error, :date_or_month_required}

  def validar(date, month) do
    with :ok <- validar_date(date),
         :ok <- validar_month(month) do
      :ok
    end
  end

  defp validar_date(nil), do: :ok
  defp validar_date(%DateTime{}), do: :ok
  defp validar_date(_), do: {:error, :invalid_date}

  defp validar_month(nil), do: :ok
  defp validar_month(m) when is_integer(m) and m in 1..12, do: :ok
  defp validar_month(_), do: {:error, :invalid_month}

  # --- Coincidencia alerta <-> vuelo ---

  @doc """
  Una alerta coincide con un vuelo si tienen la misma ruta y, además,
  coincide la fecha exacta (al minuto) o el mes de salida. Se ignora
  el criterio que sea nil.
  """
  def coincide?(
        %{origin: o, destination: d} = alerta,
        %{origin: o, destination: d, departure_at: salida}
      ) do
    fecha_coincide?(alerta.date, salida) or mes_coincide?(alerta.month, salida)
  end

  def coincide?(_alerta, _vuelo), do: false

  defp fecha_coincide?(nil, _salida), do: false
  defp fecha_coincide?(date, salida), do: Date.compare(DateTime.to_date(date), DateTime.to_date(salida)) == :eq

  defp mes_coincide?(nil, _salida), do: false
  defp mes_coincide?(month, salida), do: salida.month == month

  # --- API cliente ---

  def get(id), do: GenServer.call(via(id), :get)

  @doc "Pide al proceso (local) que adopte la versión más nueva del store"
  def refresh(pid) when is_pid(pid), do: GenServer.cast(pid, :refresh)

  # --- Callbacks ---

  @impl true
  def init({id, date, month, origin, destination, persona}) do
    Process.flag(:trap_exit, true)
    Logger.info("Process created... Alerta: #{id}")

    # Si el proceso fue reiniciado en este nodo, recupera el estado guardado
    state =
      AlertaStore.get(id) ||
        IASC.Version.stamp(%__MODULE__{
          id: id,
          date: a_minuto(date),
          month: month,
          origin: origin,
          destination: destination,
          persona: persona
        })


    if(!AlertaStore.get(id)) do
      IASC.Monitor.evento(:alertas)
      Notificador.alerta_nueva(state)
    end

    AlertaStore.put(state)
    {:ok, state, {:continue, :replicate}}
  end

  def a_minuto(nil), do: nil

  def a_minuto(%DateTime{} = dt) do
    %DateTime{dt | second: 0, microsecond: {0, 0}}
  end

  @impl true
  def handle_continue(:replicate, state) do
    AlertaStore.replicate(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:get, _from, state), do: {:reply, state, state}


  # Si Horde detecta el mismo nombre registrado en dos nodos (al reconectarse tras una
  # partición), le avisa a uno con {:shutdown, :name_conflict}. Como usamos trap_exit,
  # llega como mensaje: terminamos con razón :shutdown para que `transient` no lo reinicie.
  @impl true
  def handle_info({:EXIT, _from, reason}, state)
      when reason in [:name_conflict, {:shutdown, :name_conflict}] do
    Logger.warning("Conflicto de nombre, termina el proceso duplicado: #{inspect(state.id)}")
    {:stop, {:shutdown, :name_conflict}, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Después de un merge de stores, adopta la versión más nueva que haya en el store local
  @impl true
  def handle_cast(:refresh, state) do
    case AlertaStore.get(state.id) do
      nil ->
        {:noreply, state}

      stored ->
        winner = IASC.Version.newest(state, stored)

        if winner == stored do
          {:noreply, winner}
        else
          # el estado del proceso es más nuevo que el guardado: lo guarda y lo replica
          AlertaStore.put(winner)
          {:noreply, winner, {:continue, :replicate}}
        end
    end
  end

  def whereis(id) do
    case Horde.Registry.lookup(IASC.HordeRegistry, {:alerta, id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end
end
