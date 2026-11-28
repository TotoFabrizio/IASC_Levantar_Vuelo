defmodule Notificador.Notificador do
  use GenServer
  require Logger

  alias Alertas.AlertaStore
  alias Vuelos.VueloStore

  alias Alertas.Alerta
  alias Vuelos.Vuelo

  # Un notificador por nodo: se llama localmente desde Vuelo.init/1 y Alerta.init/1
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    Logger.info("Process created... Notificador")
    {:ok, %{}}
  end

  def vuelo_nuevo(%Vuelo{} = vuelo) do
    Logger.info("Verificando alertas...")

    vuelo
    |> AlertaStore.by_vuelo()
    |> Enum.each(fn alerta ->
      Logger.info(
        "NUEVA ALERTA para #{alerta.persona} (#{alerta.origin} -> #{alerta.destination})\n" <>
          "Vuelo #{vuelo.id}: sale #{vuelo.departure_at}"
      )
    end)
  end

  @doc "Avisa a todos los que reservaron un vuelo que se cerró"
  def vuelo_cerrado(%Vuelo{} = vuelo) do
    for {_id, reserva} <- vuelo.reservas do
      detalle =
        case reserva.estado do
          :confirmada -> "tu compra sigue confirmada (#{inspect(reserva.asientos)})"
          :cancelada -> "tu reserva fue cancelada porque no elegiste asiento"
        end

      Logger.info(
        "VUELO CERRADO para #{reserva.persona}: vuelo #{vuelo.id} " <>
          "(#{vuelo.origin} -> #{vuelo.destination}, #{vuelo.motivo_cierre}), #{detalle}"
      )
    end

    :ok
  end

  def alerta_nueva(%Alerta{} = alerta) do
    Logger.info("Verificando alertas...")

    alerta
    |> VueloStore.by_alerta()
    |> Enum.each(fn vuelo ->
      Logger.info(
        "NUEVA ALERTA para #{alerta.persona} (#{alerta.origin} -> #{alerta.destination})\n" <>
          "Vuelo #{vuelo.id}: sale #{vuelo.departure_at}"
      )
    end)
  end
end
