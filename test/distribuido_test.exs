defmodule DistribuidoTest do
  @moduledoc """
  "Si alguno de los nodos de nuestra aplicación se cae debemos asegurarnos poder
  restaurarlo a partir de los restantes (sin perder información sobre las reservas)."

  Levanta dos nodos reales con la aplicación (con `:peer`), los conecta, opera sobre un
  vuelo, mata de golpe el nodo donde vive el vuelo y verifica que el que queda lo
  restaura con todas sus reservas.

  El nodo de `mix test` no es distribuido: maneja los nodos por stdio
  (`connection: :standard_io`) y no forma parte del cluster.

  Se puede saltear con `mix test --exclude distribuido`.
  """
  use ExUnit.Case

  @moduletag :distribuido
  @moduletag timeout: 120_000

  @app :iasc_elixir_horde_minimal_example

  # El caso mínimo: con 2 nodos, el que queda tiene que poder restaurar todo solo.
  # (Con UniformQuorumDistribution esto fallaba: 1 de 2 no es mayoría.)
  @cantidad_nodos 2

  alias Vuelos.{Vuelo, VueloDynamicSupervisor, VueloStore}

  setup context do
    # Cookie al azar: los nodos solo se conectan entre ellos, no con otros nodos que
    # estén corriendo en la máquina.
    cookie = String.to_charlist("test_" <> Base.encode16(:crypto.strong_rand_bytes(6)))

    # Sin reconexión automática, una desconexión se mantiene hasta reconectar a mano
    args = if context[:sin_autoconexion], do: [~c"-kernel", ~c"dist_auto_connect", ~c"never"], else: []
    nodos = for _ <- 1..@cantidad_nodos, do: levantar_nodo(cookie, args)
    on_exit(fn -> Enum.each(nodos, fn {peer, _} -> detener(peer) end) end)

    [{p1, _} | otros] = nodos
    for {_, n} <- otros, do: true = :peer.call(p1, Node, :connect, [n])

    # Espera a que Horde vea a todos los nodos como miembros del cluster
    for {peer, _} <- nodos do
      eventualmente(fn ->
        length(:peer.call(peer, Horde.Cluster, :members, [IASC.HordeSupervisor])) == @cantidad_nodos and
          length(:peer.call(peer, Horde.Cluster, :members, [IASC.HordeRegistry])) == @cantidad_nodos
      end)
    end

    %{nodos: Map.new(nodos, fn {peer, nodo} -> {nodo, peer} end)}
  end

  test "si se cae el nodo donde vive un vuelo, otro nodo lo restaura sin perder reservas",
       %{nodos: nodos} do
    [peer | _] = Map.values(nodos)

    {:ok, id, pid} =
      :peer.call(peer, VueloDynamicSupervisor, :create_vuelo, [
        %{
          aircraft_type: "A320",
          origin: "EZE",
          destination: "MAD",
          departure_at: DateTime.add(DateTime.utc_now(), 30, :day),
          offer_expires_at: DateTime.add(DateTime.utc_now(), 7, :day),
          seats: %{ventana: 1, pasillo: 1, entre_asientos: 0}
        }
      ])

    # Se opera desde el nodo donde vive el vuelo
    caido = node(pid)
    peer_caido = nodos[caido]
    vivos = Enum.reject(nodos, fn {n, _} -> n == caido end)
    [{_, peer_vivo} | _] = vivos
    sobrevivientes = Enum.map(vivos, fn {n, _} -> n end)

    {:ok, a} = :peer.call(peer_caido, Vuelo, :reservar, [id, "A"])
    {:ok, b} = :peer.call(peer_caido, Vuelo, :reservar, [id, "B"])
    {:ok, _} = :peer.call(peer_caido, Vuelo, :elegir_asientos, [id, b, %{ventana: 1}])

    # La réplica es optimista (después de contestar): espera a que llegue a los otros nodos
    for {_, peer} <- vivos do
      eventualmente(fn ->
        case :peer.call(peer, VueloStore, :get, [id]) do
          %{reservas: %{^b => %{estado: :confirmada}}} -> true
          _ -> false
        end
      end)
    end

    # Horde también es eventualmente consistente: cada nodo se entera de qué procesos hay
    # en el cluster por un CRDT que se sincroniza cada 300 ms. Espera a que los demás nodos
    # sepan que el proceso existe: si el nodo se cae antes (fracciones de segundo después
    # de crear el vuelo), nadie sabe que había que reiniciarlo.
    for {_, peer} <- vivos do
      eventualmente(fn ->
        :peer.call(peer, Vuelo, :whereis, [id]) == pid and
          :peer.call(peer, DeltaCrdt, :to_map, [:"Elixir.IASC.HordeSupervisor.Crdt"])
          |> Map.values()
          |> Enum.any?(&match?({_, _, ^pid}, &1))
      end)
    end

    # Se cae el nodo de golpe, sin apagado ordenado
    :peer.cast(peer_caido, :erlang, :halt, [])

    # Horde reinicia el vuelo en alguno de los nodos que quedan
    eventualmente(fn ->
      case :peer.call(peer_vivo, Vuelo, :whereis, [id]) do
        nuevo when is_pid(nuevo) -> node(nuevo) in sobrevivientes
        _ -> false
      end
    end)

    vuelo = :peer.call(peer_vivo, Vuelo, :get, [id])

    # No se perdió nada: la compra de B, el asiento descontado y la reserva de A
    assert vuelo.estado == :abierto
    assert vuelo.seats == %{ventana: 0, pasillo: 1, entre_asientos: 0}
    assert %{persona: "B", estado: :confirmada, asientos: %{ventana: 1}} = vuelo.reservas[b]
    assert %{persona: "A", estado: :pendiente} = vuelo.reservas[a]

    # Y el vuelo sigue funcionando: A puede terminar su compra
    assert {:ok, %{estado: :confirmada, asientos: %{pasillo: 1}}} =
             :peer.call(peer_vivo, Vuelo, :elegir_asientos, [id, a, %{pasillo: 1}])

    assert %{estado: :cerrado, motivo_cierre: :completo} = :peer.call(peer_vivo, Vuelo, :get, [id])
  end

  # Decisión del equipo (README, Arquitectura): ante una partición cada parte sigue
  # operando y, al reconectarse, los conflictos se resuelven quedándose con el estado
  # actualizado más recientemente.
  @tag :sin_autoconexion
  test "partición: cada parte sigue operando y al reconectarse gana el cambio más reciente",
       %{nodos: nodos} do
    [{n1, p1}, {n2, p2}] = Enum.to_list(nodos)

    {:ok, id, pid} =
      :peer.call(p1, VueloDynamicSupervisor, :create_vuelo, [
        %{
          aircraft_type: "A320",
          origin: "EZE",
          destination: "MAD",
          departure_at: DateTime.add(DateTime.utc_now(), 30, :day),
          offer_expires_at: DateTime.add(DateTime.utc_now(), 7, :day),
          seats: %{ventana: 2, pasillo: 0, entre_asientos: 0}
        }
      ])

    for p <- [p1, p2] do
      eventualmente(fn ->
        :peer.call(p, VueloStore, :get, [id]) != nil and
          :peer.call(p, DeltaCrdt, :to_map, [:"Elixir.IASC.HordeSupervisor.Crdt"])
          |> Map.values()
          |> Enum.any?(&match?({_, _, ^pid}, &1))
      end)
    end

    # Se corta la red entre los dos nodos
    true = :peer.call(p1, Node, :disconnect, [n2])

    # Cada parte cree que la otra se cayó y tiene su propia copia del vuelo
    for {n, p} <- [{n1, p1}, {n2, p2}] do
      eventualmente(fn ->
        case :peer.call(p, Vuelo, :whereis, [id]) do
          vivo when is_pid(vivo) -> node(vivo) == n
          _ -> false
        end
      end)
    end

    # Las dos partes siguen atendiendo: A compra en el nodo 1 y, después, B en el nodo 2
    {:ok, a} = :peer.call(p1, Vuelo, :reservar, [id, "A"])
    {:ok, _} = :peer.call(p1, Vuelo, :elegir_asientos, [id, a, %{ventana: 1}])
    Process.sleep(10)
    {:ok, b} = :peer.call(p2, Vuelo, :reservar, [id, "B"])
    {:ok, _} = :peer.call(p2, Vuelo, :elegir_asientos, [id, b, %{ventana: 1}])

    # Se restablece la red
    true = :peer.call(p1, :net_kernel, :connect_node, [n2])

    # Queda un solo proceso para el vuelo y los dos nodos ven el mismo estado: el de B,
    # que es el más reciente. La compra de A, hecha durante la partición, se pierde.
    eventualmente(fn ->
      v1 = :peer.call(p1, Vuelo, :get, [id])
      v2 = :peer.call(p2, Vuelo, :get, [id])

      :peer.call(p1, Vuelo, :whereis, [id]) == :peer.call(p2, Vuelo, :whereis, [id]) and
        v1 == v2 and Map.has_key?(v1.reservas, b) and
        :peer.call(p1, VueloStore, :get, [id]) == :peer.call(p2, VueloStore, :get, [id])
    end)

    # Se lee del store: al reconectarse, Horde puede mover el proceso de nodo y por un
    # instante no hay proceso registrado
    vuelo = :peer.call(p1, VueloStore, :get, [id])
    assert %{persona: "B", estado: :confirmada} = vuelo.reservas[b]
    refute Map.has_key?(vuelo.reservas, a)
    assert vuelo.seats.ventana == 1
  end

  # --- Helpers ---

  defp levantar_nodo(cookie, args) do
    # Los paths de la app, sus dependencias y Elixir (los de OTP el nodo ya los tiene)
    otp = :code.root_dir()
    paths = for p <- :code.get_path(), not :lists.prefix(otp, p), do: p

    {:ok, peer, nodo} =
      :peer.start(%{
        name: :peer.random_name(~c"vuelos_test"),
        longnames: false,
        connection: :standard_io,
        args: [~c"-setcookie", cookie | args] ++ [~c"-pa" | paths],
        env: [{~c"CLUSTER_STRATEGY", ~c"local"}]
      })

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [@app], 30_000)
    {peer, nodo}
  end

  defp detener(peer) do
    :peer.stop(peer)
  catch
    _, _ -> :ok
  end

  defp eventualmente(f, intentos \\ 100) do
    cond do
      intentar(f) -> :ok
      intentos > 0 -> Process.sleep(100) && eventualmente(f, intentos - 1)
      true -> flunk("no se cumplió la condición a tiempo")
    end
  end

  defp intentar(f) do
    f.()
  catch
    _, _ -> false
  end
end
