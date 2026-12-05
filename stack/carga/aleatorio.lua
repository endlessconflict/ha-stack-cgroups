-- ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
-- wrk: cada petición pide un recurso distinto al azar para recorrer todo el conjunto.
-- PATRON lleva un %d (p. ej. /grande/%d.bin o /api/producto/%d?cache=0) y N_ARCHIVOS su máximo.
local patron = os.getenv("PATRON") or "/grande/%d.bin"
local n = tonumber(os.getenv("N_ARCHIVOS") or "400")

function setup(thread)
  thread:set("semilla", math.random(1, 1e6))
end

function init(args)
  math.randomseed(os.time() + semilla)
end

function request()
  return wrk.format("GET", string.format(patron, math.random(1, n)))
end
