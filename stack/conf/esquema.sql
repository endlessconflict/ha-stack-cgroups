-- ha-stack-cgroups: servicios en alta disponibilidad sobre una sola VM, limitados con cgroups v2
-- Esquema y datos de prueba. Se ejecuta solo en el primario; la réplica lo recibe por replicación.
CREATE DATABASE IF NOT EXISTS tienda;
USE tienda;

CREATE TABLE IF NOT EXISTS productos (
  id          INT PRIMARY KEY,
  nombre      VARCHAR(80)   NOT NULL,
  categoria   VARCHAR(20)   NOT NULL,
  precio      DECIMAL(10,2) NOT NULL,
  stock       INT           NOT NULL,
  descripcion VARCHAR(400)  NOT NULL
) ENGINE=InnoDB;

-- id = clave de idempotencia que genera el cliente (UUID): reintentar no duplica el pedido.
CREATE TABLE IF NOT EXISTS pedidos (
  id          CHAR(36)    PRIMARY KEY,
  producto_id INT         NOT NULL,
  cantidad    INT         NOT NULL,
  instancia   VARCHAR(20) NOT NULL,
  creado      TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3)
) ENGINE=InnoDB;

-- 200 000 productos de ~450 bytes (unos 100 MB en InnoDB), cargados en 20 transacciones de 10 000 filas.
-- Con una sola transacción de 200 000 filas (~70 MB de eventos ROW en el binlog) la réplica la aplicó de
-- una vez, superó su memory.max de 640 MiB y el OOM killer del cgroup la mató (incidente del 28/11/2026).
SET SESSION cte_max_recursion_depth = 10001;
DELIMITER //
CREATE PROCEDURE cargar_productos()
BEGIN
  DECLARE lote INT DEFAULT 0;
  WHILE lote < 20 DO
    INSERT INTO productos
    WITH RECURSIVE n(i) AS (SELECT lote * 10000 + 1 UNION ALL SELECT i + 1 FROM n WHERE i < (lote + 1) * 10000)
    SELECT i,
           CONCAT('Producto ', i),
           ELT(1 + i % 6, 'hogar', 'tecnologia', 'ropa', 'deportes', 'libros', 'jardin'),
           ROUND(5 + (i * 7919 % 99500) / 100, 2),
           i % 500,
           REPEAT(SUBSTRING(MD5(i), 1, 16), 20)
    FROM n;
    SET lote = lote + 1;
  END WHILE;
END//
DELIMITER ;
CALL cargar_productos();
DROP PROCEDURE cargar_productos;
