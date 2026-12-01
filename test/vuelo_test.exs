defmodule Vuelos.VueloTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Vuelos.{Vuelo, VueloDynamicSupervisor}

  defp crear_vuelo(seats) do
    {:ok, id, _pid} =
      VueloDynamicSupervisor.create_vuelo(%{
        aircraft_type: "A320",
        origin: "EZE",
        destination: "MAD",
        departure_at: DateTime.add(DateTime.utc_now(), 30, :day),
        offer_expires_at: DateTime.add(DateTime.utc_now(), 7, :day),
        seats: seats
      })

    on_exit(fn -> VueloDynamicSupervisor.delete_vuelo(id) end)
    id
  end

  defp datos_vuelo do
    %{
      aircraft_type: "Boeing 737",
      origin: "EZE",
      destination: "MAD",
      departure_at: DateTime.add(DateTime.utc_now(), 30, :day),
      offer_expires_at: DateTime.add(DateTime.utc_now(), 7, :day),
      seats: %{ventana: 1, pasillo: 1, entre_asientos: 1}
    }
  end

  describe "publicar un vuelo" do
    # "La información que la aerolínea debe proporcionar al sistema es: tipo de avión,
    # cantidad de asientos por tipo, fecha y horario del vuelo, lugar de origen, lugar de
    # destino, tiempo de oferta."
    test "la aerolínea tiene que dar todos los datos del vuelo" do
      for campo <- [:aircraft_type, :seats, :departure_at, :origin, :destination, :offer_expires_at] do
        datos = Map.delete(datos_vuelo(), campo)

        assert {:error, {:missing_keys, [^campo]}} = VueloDynamicSupervisor.create_vuelo(datos),
               "se publicó un vuelo sin #{campo}"
      end
    end

    test "un vuelo con todos los datos se publica con lo que informó la aerolínea" do
      datos = datos_vuelo()
      {:ok, id, _pid} = VueloDynamicSupervisor.create_vuelo(datos)
      on_exit(fn -> VueloDynamicSupervisor.delete_vuelo(id) end)

      assert %{
               aircraft_type: "Boeing 737",
               origin: "EZE",
               destination: "MAD",
               seats: %{ventana: 1, pasillo: 1, entre_asientos: 1},
               estado: :abierto
             } = Vuelo.get(id)
    end

    # "Cantidad de asientos por tipo (ventana, pasillo y/o entre asientos)": no hace falta
    # que el avión tenga los tres tipos.
    test "se puede publicar con solo algunos tipos de asiento" do
      datos = %{datos_vuelo() | seats: %{ventana: 2, pasillo: 1}}
      {:ok, id, _pid} = VueloDynamicSupervisor.create_vuelo(datos)
      on_exit(fn -> VueloDynamicSupervisor.delete_vuelo(id) end)

      assert Vuelo.get(id).seats == %{ventana: 2, pasillo: 1, entre_asientos: 0}

      # Al no haber asientos entre medio, pedirlos se rechaza y se puede volver a elegir
      {:ok, r} = Vuelo.reservar(id, "P")
      assert {:error, {:not_enough_seats, _}} = Vuelo.elegir_asientos(id, r, %{entre_asientos: 1})
      assert {:ok, _} = Vuelo.elegir_asientos(id, r, %{ventana: 1})
    end

    test "rechaza tipos de asiento desconocidos o cantidades inválidas" do
      for seats <- [%{}, %{primera: 3}, %{ventana: -1}, %{ventana: "2"}] do
        assert {:error, {:invalid_seats, _}} =
                 VueloDynamicSupervisor.create_vuelo(%{datos_vuelo() | seats: seats}),
               "aceptó seats: #{inspect(seats)}"
      end
    end
  end

  test "reservar no descuenta asientos y permite sobrevender" do
    id = crear_vuelo(%{ventana: 1, pasillo: 0, entre_asientos: 0})

    {:ok, r1} = Vuelo.reservar(id, "A")
    {:ok, r2} = Vuelo.reservar(id, "B")
    {:ok, r3} = Vuelo.reservar(id, "C")

    assert length(Enum.uniq([r1, r2, r3])) == 3
    assert Vuelo.get(id).seats.ventana == 1
    assert {:ok, %{estado: :pendiente, persona: "A"}} = Vuelo.get_reserva(id, r1)
  end

  test "escenario del enunciado: A demora, B compra ventana, C compra pasillo" do
    id = crear_vuelo(%{ventana: 1, pasillo: 1, entre_asientos: 0})

    {:ok, a} = Vuelo.reservar(id, "A")
    {:ok, b} = Vuelo.reservar(id, "B")

    assert {:ok, %{estado: :confirmada, asientos: %{ventana: 1}}} =
             Vuelo.elegir_asientos(id, b, %{ventana: 1})

    {:ok, c} = Vuelo.reservar(id, "C")

    # A pide ventana, ya no hay: la reserva sigue pendiente para volver a elegir
    assert {:error, {:not_enough_seats, %{faltantes: %{ventana: 1}, disponibles: disp}}} =
             Vuelo.elegir_asientos(id, a, %{ventana: 1})

    assert disp == %{ventana: 0, pasillo: 1, entre_asientos: 0}
    assert {:ok, %{estado: :pendiente}} = Vuelo.get_reserva(id, a)

    log =
      capture_log(fn ->
        assert {:ok, %{estado: :confirmada, asientos: %{pasillo: 1}}} =
                 Vuelo.elegir_asientos(id, c, %{pasillo: 1})
      end)

    # "Al usuario A se le notifica que ese vuelo ya quedó cerrado por lo cual se le cancela
    # la reserva." Y "siempre que un vuelo es cerrado, se les notifica a todas las personas
    # que reservaron el vuelo": también a B y C, que compraron.
    assert log =~ ~r/VUELO CERRADO para A: vuelo #{id} .*cancelada/
    assert log =~ ~r/VUELO CERRADO para B: vuelo #{id} .*confirmada/
    assert log =~ ~r/VUELO CERRADO para C: vuelo #{id} .*confirmada/

    # Se vendió todo: el vuelo cierra y a A se le cancela la reserva
    vuelo = Vuelo.get(id)
    assert vuelo.seats == %{ventana: 0, pasillo: 0, entre_asientos: 0}
    assert vuelo.estado == :cerrado
    assert vuelo.motivo_cierre == :completo
    assert {:ok, %{estado: :cancelada}} = Vuelo.get_reserva(id, a)
    assert {:ok, %{estado: :confirmada}} = Vuelo.get_reserva(id, b)
    assert {:error, :vuelo_cerrado} = Vuelo.elegir_asientos(id, a, %{pasillo: 1})
    assert {:error, :vuelo_cerrado} = Vuelo.reservar(id, "D")
  end

  test "al vencer la oferta se cierra el vuelo y se cancelan las reservas pendientes" do
    id = crear_vuelo(%{ventana: 5, pasillo: 5, entre_asientos: 5})
    {:ok, pendiente} = Vuelo.reservar(id, "A")
    {:ok, comprada} = Vuelo.reservar(id, "B")
    {:ok, _} = Vuelo.elegir_asientos(id, comprada, %{pasillo: 1})

    # Simula que pasó el tiempo de oferta y dispara el timer
    pid = Vuelo.whereis(id)
    :sys.replace_state(pid, &%{&1 | offer_expires_at: DateTime.add(DateTime.utc_now(), -1, :second)})

    log =
      capture_log(fn ->
        send(pid, :fin_oferta)
        Vuelo.get(id)
      end)

    assert log =~ ~r/VUELO CERRADO para A: vuelo #{id} .*cancelada/
    assert log =~ ~r/VUELO CERRADO para B: vuelo #{id} .*confirmada/

    vuelo = Vuelo.get(id)
    assert vuelo.estado == :cerrado
    assert vuelo.motivo_cierre == :oferta_vencida
    assert vuelo.reservas[pendiente].estado == :cancelada
    assert vuelo.reservas[comprada].estado == :confirmada
    assert Vuelos.VueloStore.get(id).estado == :cerrado
  end

  test "el timer no cierra el vuelo si la oferta todavía no venció" do
    id = crear_vuelo(%{ventana: 1, pasillo: 0, entre_asientos: 0})
    send(Vuelo.whereis(id), :fin_oferta)
    assert Vuelo.get(id).estado == :abierto
  end

  test "un vuelo publicado con la oferta ya vencida se cierra al arrancar" do
    {:ok, id, _pid} =
      VueloDynamicSupervisor.create_vuelo(%{
        aircraft_type: "E190",
        origin: "EZE",
        destination: "COR",
        departure_at: DateTime.add(DateTime.utc_now(), 30, :day),
        offer_expires_at: DateTime.add(DateTime.utc_now(), -1, :hour),
        seats: %{ventana: 1, pasillo: 1, entre_asientos: 1}
      })

    on_exit(fn -> VueloDynamicSupervisor.delete_vuelo(id) end)

    assert %{estado: :cerrado, motivo_cierre: :oferta_vencida} = Vuelo.get(id)
    assert {:error, :vuelo_cerrado} = Vuelo.reservar(id, "A")
  end

  test "se pueden combinar tipos de asiento distintos en un mismo pedido" do
    id = crear_vuelo(%{ventana: 2, pasillo: 2, entre_asientos: 1})
    {:ok, r} = Vuelo.reservar(id, "P")

    assert {:ok, %{asientos: %{ventana: 2, pasillo: 1}}} =
             Vuelo.elegir_asientos(id, r, %{ventana: 2, pasillo: 1})

    assert Vuelo.get(id).seats == %{ventana: 0, pasillo: 1, entre_asientos: 1}
  end

  test "errores: reserva confirmada, inexistente, pedido inválido y persona inválida" do
    id = crear_vuelo(%{ventana: 2, pasillo: 0, entre_asientos: 0})
    {:ok, r} = Vuelo.reservar(id, "P")

    assert {:error, :invalid_request} = Vuelo.elegir_asientos(id, r, %{ventana: 0})
    assert {:error, :invalid_request} = Vuelo.elegir_asientos(id, r, %{primera: 1})
    assert {:error, :invalid_request} = Vuelo.elegir_asientos(id, r, %{cualquiera: 1})
    assert {:ok, _} = Vuelo.elegir_asientos(id, r, %{ventana: 1})

    assert {:error, {:reserva_no_pendiente, :confirmada}} =
             Vuelo.elegir_asientos(id, r, %{ventana: 1})

    assert {:error, :reserva_not_found} = Vuelo.elegir_asientos(id, "nope", %{ventana: 1})
    assert {:error, :invalid_persona} = Vuelo.reservar(id, "")
  end

  test "las reservas se guardan en el store (para recuperarlas si cae el nodo)" do
    id = crear_vuelo(%{ventana: 1, pasillo: 0, entre_asientos: 0})
    {:ok, r} = Vuelo.reservar(id, "P")
    {:ok, _} = Vuelo.elegir_asientos(id, r, %{ventana: 1})

    stored = Vuelos.VueloStore.get(id)
    assert %{estado: :confirmada, asientos: %{ventana: 1}} = stored.reservas[r]
    assert stored.seats.ventana == 0
  end

  # "Miles de usuarios tratan de reservar y elegir el asiento" "en tiempo real y sincronizada
  # entre múltiples usuarios": muchas personas eligen a la vez el último asiento y solo una
  # lo consigue, sin vender de más.
  test "muchas personas eligen a la vez el último asiento: solo una lo compra" do
    id = crear_vuelo(%{ventana: 1, pasillo: 0, entre_asientos: 0})
    reservas = for i <- 1..50, do: elem(Vuelo.reservar(id, "P#{i}"), 1)

    resultados =
      reservas
      |> Task.async_stream(&Vuelo.elegir_asientos(id, &1, %{ventana: 1}), max_concurrency: 50)
      |> Enum.map(fn {:ok, r} -> r end)

    assert [{:ok, %{estado: :confirmada}}] = Enum.filter(resultados, &match?({:ok, _}, &1))
    assert Enum.count(resultados, &match?({:error, _}, &1)) == 49

    vuelo = Vuelo.get(id)
    assert vuelo.seats.ventana == 0
    assert Enum.count(vuelo.reservas, fn {_, r} -> r.estado == :confirmada end) == 1
  end

  test "si el proceso de un vuelo se cae, se reinicia con sus reservas" do
    id = crear_vuelo(%{ventana: 2, pasillo: 0, entre_asientos: 0})
    {:ok, a} = Vuelo.reservar(id, "A")
    {:ok, b} = Vuelo.reservar(id, "B")
    {:ok, _} = Vuelo.elegir_asientos(id, b, %{ventana: 1})
    viejo = Vuelo.whereis(id)

    Process.exit(viejo, :kill)
    esperar_reinicio(id, viejo)

    vuelo = Vuelo.get(id)
    assert vuelo.seats.ventana == 1
    assert %{persona: "A", estado: :pendiente} = vuelo.reservas[a]
    assert %{persona: "B", estado: :confirmada} = vuelo.reservas[b]
    assert {:ok, _} = Vuelo.elegir_asientos(id, a, %{ventana: 1})
  end

  defp esperar_reinicio(id, viejo, intentos \\ 50) do
    case Vuelo.whereis(id) do
      pid when is_pid(pid) and pid != viejo ->
        pid

      _ when intentos > 0 ->
        Process.sleep(20)
        esperar_reinicio(id, viejo, intentos - 1)

      _ ->
        flunk("el vuelo #{id} no se reinició")
    end
  end
end
