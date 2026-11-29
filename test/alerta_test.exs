defmodule Alertas.AlertaTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Alertas.{Alerta, AlertaDynamicSupervisor, AlertaStore}
  alias Vuelos.{Vuelo, VueloDynamicSupervisor}

  # Cada test usa una ruta propia para no cruzarse con vuelos/alertas de otros tests
  defp ruta, do: {"O" <> Alerta.new_id(), "D" <> Alerta.new_id()}

  defp crear_alerta(date, month, {origin, destination}, persona) do
    {:ok, id, _pid} = AlertaDynamicSupervisor.create_alerta(date, month, origin, destination, persona)
    on_exit(fn -> AlertaDynamicSupervisor.delete_alerta(id) end)
    id
  end

  defp crear_vuelo({origin, destination}, departure_at, offer_expires_at \\ nil) do
    {:ok, id, _pid} =
      VueloDynamicSupervisor.create_vuelo(%{
        aircraft_type: "A320",
        origin: origin,
        destination: destination,
        departure_at: departure_at,
        offer_expires_at: offer_expires_at || DateTime.add(DateTime.utc_now(), 7, :day),
        seats: %{ventana: 1, pasillo: 1, entre_asientos: 1}
      })

    on_exit(fn -> VueloDynamicSupervisor.delete_vuelo(id) end)
    id
  end

  defp vuelo(origin, destination, departure_at),
    do: %{origin: origin, destination: destination, departure_at: departure_at}

  defp alerta(origin, destination, date, month),
    do: %{origin: origin, destination: destination, date: date, month: month}

  describe "validación" do
    test "pide fecha o mes, y los valida" do
      assert {:error, :date_or_month_required} = Alerta.validar(nil, nil)
      assert {:error, :invalid_month} = Alerta.validar(nil, 13)
      assert {:error, :invalid_month} = Alerta.validar(nil, 0)
      assert {:error, :invalid_date} = Alerta.validar("2026-12-01", nil)
      assert :ok = Alerta.validar(nil, 12)
      assert :ok = Alerta.validar(DateTime.utc_now(), nil)
      assert :ok = Alerta.validar(DateTime.utc_now(), 12)
    end

    test "una alerta inválida no levanta proceso" do
      assert {:error, :date_or_month_required} =
               AlertaDynamicSupervisor.create_alerta(nil, nil, "EZE", "MAD", "P")
    end
  end

  describe "coincidencia con vuelos" do
    @salida ~U[2026-12-15 18:30:00Z]

    test "por fecha: mismo día aunque sea otra hora" do
      assert Alerta.coincide?(alerta("EZE", "MAD", ~U[2026-12-15 08:00:00Z], nil), vuelo("EZE", "MAD", @salida))
      refute Alerta.coincide?(alerta("EZE", "MAD", ~U[2026-12-16 18:30:00Z], nil), vuelo("EZE", "MAD", @salida))
    end

    test "por mes" do
      assert Alerta.coincide?(alerta("EZE", "MAD", nil, 12), vuelo("EZE", "MAD", @salida))
      refute Alerta.coincide?(alerta("EZE", "MAD", nil, 11), vuelo("EZE", "MAD", @salida))
    end

    test "con fecha y mes alcanza con que coincida uno" do
      assert Alerta.coincide?(alerta("EZE", "MAD", ~U[2026-12-01 00:00:00Z], 12), vuelo("EZE", "MAD", @salida))
      assert Alerta.coincide?(alerta("EZE", "MAD", ~U[2026-12-15 00:00:00Z], 3), vuelo("EZE", "MAD", @salida))
      refute Alerta.coincide?(alerta("EZE", "MAD", ~U[2026-12-01 00:00:00Z], 3), vuelo("EZE", "MAD", @salida))
    end

    test "la ruta tiene que ser la misma y en el mismo sentido" do
      refute Alerta.coincide?(alerta("EZE", "BCN", nil, 12), vuelo("EZE", "MAD", @salida))
      refute Alerta.coincide?(alerta("MAD", "EZE", nil, 12), vuelo("EZE", "MAD", @salida))
    end
  end

  describe "ciclo de vida" do
    test "se guarda en el store con la fecha truncada al minuto" do
      date = ~U[2026-12-15 18:30:45.123456Z]
      id = crear_alerta(date, nil, ruta(), "Ana")

      assert %Alerta{persona: "Ana", date: ~U[2026-12-15 18:30:00Z]} = Alerta.get(id)
      assert AlertaStore.get(id) == Alerta.get(id)
    end

    test "borrar la saca del store y termina el proceso" do
      id = crear_alerta(nil, 5, ruta(), "Ana")
      pid = Alerta.whereis(id)

      assert :ok = AlertaDynamicSupervisor.delete_alerta(id)
      refute Process.alive?(pid)
      assert AlertaStore.get(id) == nil
      assert {:error, :not_found} = AlertaDynamicSupervisor.delete_alerta(id)
    end

    test "si el proceso se cae, se reinicia con el estado del store y no vuelve a notificar" do
      {o, d} = r = ruta()
      salida = DateTime.add(DateTime.utc_now(), 30, :day)
      crear_vuelo(r, salida)
      id = crear_alerta(nil, salida.month, r, "Ana")
      viejo = Alerta.whereis(id)

      log =
        capture_log(fn ->
          Process.exit(viejo, :kill)
          nuevo = esperar_reinicio(id, viejo)
          assert %Alerta{persona: "Ana", origin: ^o, destination: ^d} = Alerta.get(id)
          assert nuevo != viejo
        end)

      refute log =~ "NUEVA ALERTA para Ana"
    end
  end

  describe "notificaciones" do
    test "al crear una alerta avisa de los vuelos abiertos que ya coinciden" do
      r = ruta()
      salida = DateTime.add(DateTime.utc_now(), 30, :day)
      vuelo_id = crear_vuelo(r, salida)

      log = capture_log(fn -> crear_alerta(nil, salida.month, r, "Ana") end)

      assert log =~ "NUEVA ALERTA para Ana"
      assert log =~ "Vuelo #{vuelo_id}"
    end

    # "El sistema alerta a todos los interesados que coinciden sus criterios de búsqueda"
    test "al publicar un vuelo avisa a todos los interesados que coinciden, y solo a esos" do
      {o, d} = r = ruta()
      salida = DateTime.add(DateTime.utc_now(), 30, :day)
      otro_mes = rem(salida.month, 12) + 1

      # Muchos usuarios con la misma alerta, más otros por fecha o por mes
      iguales = for i <- 1..5, do: "Igual#{i}"
      Enum.each(iguales, &crear_alerta(nil, salida.month, r, &1))
      crear_alerta(salida, nil, r, "PorFecha")
      crear_alerta(nil, salida.month, r, "PorMes")

      # No coinciden: otro mes, otra fecha, otra ruta, la ruta al revés
      crear_alerta(nil, otro_mes, r, "OtroMes")
      crear_alerta(DateTime.add(salida, 1, :day), nil, r, "OtraFecha")
      crear_alerta(nil, salida.month, {o, "X" <> d}, "OtraRuta")
      crear_alerta(nil, salida.month, {d, o}, "Vuelta")

      log = capture_log(fn -> crear_vuelo(r, salida) end)

      for persona <- iguales ++ ["PorFecha", "PorMes"] do
        assert log =~ "NUEVA ALERTA para #{persona} ", "no se notificó a #{persona}"
      end

      for persona <- ["OtroMes", "OtraFecha", "OtraRuta", "Vuelta"] do
        refute log =~ "NUEVA ALERTA para #{persona} ", "se notificó a #{persona} sin coincidir"
      end
    end

    test "no avisa de vuelos cerrados" do
      r = ruta()
      salida = DateTime.add(DateTime.utc_now(), 30, :day)
      # oferta vencida: el vuelo se cierra al arrancar
      vuelo_id = crear_vuelo(r, salida, DateTime.add(DateTime.utc_now(), -1, :hour))
      assert %{estado: :cerrado} = Vuelo.get(vuelo_id)

      log = capture_log(fn -> crear_alerta(nil, salida.month, r, "Ana") end)

      refute log =~ "NUEVA ALERTA para Ana"
    end
  end

  defp esperar_reinicio(id, viejo, intentos \\ 50) do
    case Alerta.whereis(id) do
      pid when is_pid(pid) and pid != viejo ->
        pid

      _ when intentos > 0 ->
        Process.sleep(20)
        esperar_reinicio(id, viejo, intentos - 1)

      _ ->
        flunk("la alerta #{id} no se reinició")
    end
  end
end
