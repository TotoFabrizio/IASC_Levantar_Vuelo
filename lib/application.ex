defmodule IascHordeExample.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [ #libcluster
      IASC.HordeRegistry,

      {Vuelos.VueloStore, []},
      {Alertas.AlertaStore, []},
      Vuelos.Sync,
      Alertas.Sync,
      Notificador.Notificador,
      IASC.Monitor,

      {IASC.HordeSupervisor,
        [strategy: :one_for_one,
        distribution_strategy: Horde.UniformDistribution,
        process_redistribution: :active
      ]
        },

      IASC.NodeObserver.Supervisor,
      {Cluster.Supervisor, [topologies(), [name: IASC.ClusterSupervisor]]},
    ]


    opts = [strategy: :one_for_one, name: IascHordeExample.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp topologies do
    if Node.alive?(), do: estrategia(), else: []
  end

  defp estrategia do
    default = if match?({:win32, _}, :os.type()), do: "local", else: "gossip"

    case System.get_env("CLUSTER_STRATEGY", default) do
      "local" ->
        [vuelos: [strategy: Cluster.Strategy.LocalEpmd]]

      "gossip" ->
        config =
          case System.get_env("GOSSIP_MULTICAST_IF") do
            nil -> []
            ip -> [multicast_if: ip]
          end

        [vuelos: [strategy: Cluster.Strategy.Gossip, config: config]]
    end
  end
end
