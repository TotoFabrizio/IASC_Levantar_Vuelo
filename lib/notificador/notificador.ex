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
