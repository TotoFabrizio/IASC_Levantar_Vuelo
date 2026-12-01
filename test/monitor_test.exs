defmodule IASC.MonitorTest do
  use ExUnit.Case

  test "totalizar suma los contadores y toma el máximo de vuelos y alertas" do
    base = %{reservas_por_intervalo: 0, compras_por_intervalo: 0, rechazos_por_intervalo: 0,
            consultas_por_intervalo: 0, alertas_por_intervalo: 0, procesos: 0, memoria_mb: 0}
    n1 = %{base | reservas_por_intervalo: 3, procesos: 100} |> Map.merge(%{vuelos: 2, alertas: 1})
    n2 = %{base | reservas_por_intervalo: 2, procesos: 120} |> Map.merge(%{vuelos: 1, alertas: 1})

    total = IASC.Monitor.totalizar([n1, n2])
    assert total.reservas_por_intervalo == 5
    assert total.procesos == 220
    assert total.vuelos == 2
    assert total.alertas == 1
  end
end
