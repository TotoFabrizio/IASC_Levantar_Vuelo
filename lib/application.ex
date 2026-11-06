defmodule IascHordeExample.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Cluster.Supervisor, [topologies(), [name: MinimalExample.ClusterSupervisor]]}, #libcluster
      IASC.HordeRegistry,

      {Vuelos.VueloStore, []},
      {Alertas.AlertaStore, []},
      Vuelos.Sync,
      Alertas.Sync,
      Notificador.Notificador,
      IASC.Monitor,

      # https://hexdocs.pm/horde/Horde.UniformQuorumDistribution.html
      {IASC.HordeSupervisor,
        [strategy: :one_for_one,
        distribution_strategy: Horde.UniformQuorumDistribution,
        process_redistribution: :active
      ]
        },

      IASC.NodeObserver.Supervisor, # node supervisor. Not from Horde
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html for other strategies and supported options
    opts = [strategy: :one_for_one, name: IascHordeExample.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp topologies do
    hosts =
      System.get_env("CLUSTER_HOSTS", "node1@DESKTOP-H6V1B8A")
      |> String.split(",", trim: true)
      |> Enum.map(&String.to_atom/1)

    [horde_minimal_example: [strategy: Cluster.Strategy.Epmd, config: [hosts: hosts]]]
  end
end
