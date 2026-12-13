-- Pruebas de seguridad y reglas de negocio (se ejecutan en el pipeline CI).
-- Si cualquier expectativa no se cumple, psql termina con error y el despliegue se detiene.
\set ON_ERROR_STOP on
\echo '== Pruebas de seguridad WarmiStock =='

-- P1: el primer usuario (configuración inicial) es administrador
insert into auth.users(id, email, raw_user_meta_data) values
 ('11111111-1111-1111-1111-111111111111', 'admin@prueba.pe', '{"nombre":"Admin"}');
do $$ begin
  if (select rol from perfiles where email='admin@prueba.pe') <> 'admin' then raise exception 'FALLO P1: el primer usuario no es admin'; end if;
end $$;
\echo 'P1 ok: primer usuario = administrador'

-- P2: nadie puede registrarse por su cuenta
do $$ begin
  insert into auth.users(id, email) values ('33333333-3333-3333-3333-333333333333', 'intruso@prueba.pe');
  raise exception 'FALLO P2: se permitio un registro libre';
exception when raise_exception then
  if sqlerrm not like 'Registro no autorizado%' then raise; end if;
end $$;
\echo 'P2 ok: registro libre bloqueado'

-- P3: una cuenta autorizada por el admin recibe el rol y el área asignados
insert into usuarios_autorizados(email, nombre, rol, area) values ('prod@prueba.pe', 'Produccion', 'produccion', 'Moldeado (fibra y resina)');
insert into auth.users(id, email) values ('22222222-2222-2222-2222-222222222222', 'prod@prueba.pe');
do $$ begin
  if (select rol from perfiles where email='prod@prueba.pe') <> 'produccion' then raise exception 'FALLO P3: rol asignado incorrecto'; end if;
  if not (select usado from usuarios_autorizados where email='prod@prueba.pe') then raise exception 'FALLO P3: autorizacion no consumida'; end if;
end $$;
\echo 'P3 ok: alta de usuario solo por autorizacion del admin'


-- Sesión como usuario de Producción
set role authenticated;
select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false) \g /dev/null

-- P4: salida permitida y descuento de stock
insert into movimientos(producto_id, tipo, cantidad, motivo, area)
  select id, 'salida', 5, 'Prueba CI', 'Moldeado (fibra y resina)' from productos where codigo = 'MP-RES-001';
do $$ begin
  if (select stock_actual from productos where codigo='MP-RES-001') <> 85 then raise exception 'FALLO P4: stock esperado 85'; end if;
end $$;
\echo 'P4 ok: salida registrada, stock 90 -> 85'

-- P5: producción no puede registrar entradas (RLS)
do $$ begin
  insert into movimientos(producto_id, tipo, cantidad, motivo) select id, 'entrada', 5, 'x' from productos where codigo = 'MP-RES-001';
  raise exception 'FALLO P5: produccion registro una entrada';
exception when insufficient_privilege then null; end $$;
\echo 'P5 ok: entrada bloqueada por RLS'

-- P6: stock insuficiente
do $$ begin
  insert into movimientos(producto_id, tipo, cantidad, motivo) select id, 'salida', 999, 'x' from productos where codigo = 'MP-RES-001';
  raise exception 'FALLO P6: se permitio stock negativo';
exception when raise_exception then
  if sqlerrm not like 'Stock insuficiente%' then raise; end if;
end $$;
\echo 'P6 ok: salida mayor al stock rechazada'

-- P7: no puede escalar su propio rol
update perfiles set rol = 'admin' where id = auth.uid();
do $$ begin
  if (select rol from perfiles where id = auth.uid()) <> 'produccion' then raise exception 'FALLO P7: escalamiento de rol'; end if;
end $$;
\echo 'P7 ok: autoescalamiento de rol bloqueado'

-- P8: no puede editar el stock directamente
update productos set stock_actual = 9999 where codigo = 'MP-RES-001';
do $$ begin
  if (select stock_actual from productos where codigo='MP-RES-001') <> 85 then raise exception 'FALLO P8: stock editado directamente'; end if;
end $$;
\echo 'P8 ok: edicion directa de stock bloqueada'

-- P13: producción no puede crear pedidos ni autorizar usuarios
do $$ begin
  insert into pedidos(cliente, producto_tipo, cantidad) values ('x', 'Maniquí', 1);
  raise exception 'FALLO P13: produccion creo un pedido';
exception when insufficient_privilege then null; end $$;
do $$ begin
  insert into usuarios_autorizados(email, nombre, rol) values ('otro@prueba.pe', 'Otro', 'admin');
  raise exception 'FALLO P13: produccion autorizo un usuario';
exception when insufficient_privilege then null; end $$;
\echo 'P13 ok: produccion no crea pedidos ni usuarios'

-- Sesión como Administrador
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false) \g /dev/null

-- P9: el admin cambia el costo pero el stock se protege
update productos set stock_actual = 9999, costo_unitario = 17.20 where codigo = 'MP-RES-001';
do $$ begin
  if (select stock_actual from productos where codigo='MP-RES-001') <> 85 then raise exception 'FALLO P9: stock modificado por admin'; end if;
  if (select costo_unitario from productos where codigo='MP-RES-001') <> 17.20 then raise exception 'FALLO P9: costo no actualizado'; end if;
end $$;
\echo 'P9 ok: costo actualizado, stock protegido'

-- P10: inventario físico genera ajuste con responsable
do $$ declare m movimientos; begin
  m := registrar_conteo((select id from productos where codigo='MP-RES-001'), 83, 'balde endurecido');
  if m.cantidad <> -2 or m.usuario_id <> '11111111-1111-1111-1111-111111111111' then raise exception 'FALLO P10: ajuste incorrecto'; end if;
end $$;
\echo 'P10 ok: conteo 83 vs 85 genera ajuste -2'

-- P11: auditoría del cambio de costo
do $$ begin
  if not exists (select 1 from auditoria where accion='UPDATE' and datos_antes->>'costo_unitario'='16.50' and datos_despues->>'costo_unitario'='17.20')
  then raise exception 'FALLO P11: cambio de costo sin auditoria'; end if;
end $$;
\echo 'P11 ok: auditoria registrada'

-- P14: un despacho genera ticket y descuenta el producto terminado
do $$ declare d despachos; antes numeric; begin
  select stock_actual into antes from productos where codigo='PT-MAN-002';
  insert into despachos(producto_id, tipo_producto, modelo, color, cantidad, destino)
    values ((select id from productos where codigo='PT-MAN-002'), 'Maniquí masculino', 'Warmi', 'Blanco', 2, 'Talca') returning * into d;
  if d.codigo not like 'TKT-%' then raise exception 'FALLO P14: sin ticket'; end if;
  if (select stock_actual from productos where codigo='PT-MAN-002') <> antes - 2 then raise exception 'FALLO P14: stock no descontado'; end if;
end $$;
\echo 'P14 ok: despacho con ticket y salida automatica'

-- P15: no se despacha más de lo que hay ni materias primas
do $$ begin
  insert into despachos(producto_id, tipo_producto, cantidad, destino) values ((select id from productos where codigo='PT-PER-001'), 'Figura', 999, 'Lima');
  raise exception 'FALLO P15: despacho sin stock';
exception when raise_exception then if sqlerrm not like 'Stock insuficiente%' then raise; end if; end $$;
do $$ begin
  insert into despachos(producto_id, tipo_producto, cantidad, destino) values ((select id from productos where codigo='MP-RES-001'), 'Resina', 1, 'Lima');
  raise exception 'FALLO P15: se despacho materia prima';
exception when raise_exception then if sqlerrm not like 'Solo se despachan%' then raise; end if; end $$;
\echo 'P15 ok: despachos invalidos rechazados'

-- P16: el vehículo no sale con bultos pendientes; el check registra quién cargó
do $$ declare c bigint; begin
  insert into cargas(vehiculo_placa, destino) values ('XYZ-999', 'Talca') returning id into c;
  update despachos set carga_id = c where codigo = (select max(codigo) from despachos);
  begin
    update cargas set estado = 'en_ruta' where id = c;
    raise exception 'FALLO P16: salio con pendientes';
  exception when raise_exception then if sqlerrm not like 'Faltan%' then raise; end if; end;
  update despachos set cargado = true where carga_id = c;
  if exists (select 1 from despachos where carga_id = c and (cargado_por is null or cargado_en is null)) then raise exception 'FALLO P16: check sin responsable'; end if;
  update cargas set estado = 'en_ruta' where id = c;
end $$;
\echo 'P16 ok: control de carga con checklist'

-- P17: el ticket no se puede alterar después de emitido
do $$ begin
  update despachos set cantidad = 50 where codigo = (select max(codigo) from despachos);
  raise exception 'FALLO P17: ticket modificado';
exception when raise_exception then if sqlerrm not like 'El ticket no se puede%' then raise; end if; end $$;
\echo 'P17 ok: ticket inmutable'

-- P18: una compra actualiza el costo promedio ponderado y las salidas se valorizan
do $$ declare st numeric; c0 numeric; esperado numeric; m movimientos; begin
  select stock_actual, costo_unitario into st, c0 from productos where codigo='MP-SIL-001';
  esperado := round((st*c0 + 10*80) / (st+10), 2);
  insert into movimientos(producto_id, tipo, cantidad, motivo, costo_unitario)
    values ((select id from productos where codigo='MP-SIL-001'), 'entrada', 10, 'Compra P18', 80);
  if (select costo_unitario from productos where codigo='MP-SIL-001') <> esperado then raise exception 'FALLO P18: costo promedio incorrecto'; end if;
  insert into movimientos(producto_id, tipo, cantidad, motivo)
    values ((select id from productos where codigo='MP-SIL-001'), 'salida', 1, 'Consumo P18') returning * into m;
  if m.costo_unitario is distinct from esperado then raise exception 'FALLO P18: salida sin valorizar'; end if;
end $$;
\echo 'P18 ok: costo promedio ponderado y salidas valorizadas'

-- P19: el despacho guarda el precio y el costo de ese momento, y no se pueden cambiar
do $$ declare d despachos; begin
  select * into d from despachos where codigo = (select max(codigo) from despachos);
  if d.precio_unitario is distinct from (select precio_venta from productos where id=d.producto_id)
     or d.costo_unitario is distinct from (select costo_unitario from productos where id=d.producto_id) then
    raise exception 'FALLO P19: despacho sin precio/costo'; end if;
  begin
    update despachos set precio_unitario = 1 where id = d.id;
    raise exception 'FALLO P19: precio del ticket modificado';
  exception when raise_exception then if sqlerrm not like 'El ticket no se puede%' then raise; end if; end;
end $$;
\echo 'P19 ok: precio y costo del despacho fijados'

-- P20: desde la aplicación nadie quita el rol ni desactiva a un administrador
do $$ begin
  begin
    update perfiles set rol = 'almacen' where email = 'admin@prueba.pe';
    raise exception 'FALLO P20: se cambio el rol de un administrador';
  exception when raise_exception then if sqlerrm not like 'No se puede quitar%' then raise; end if; end;
  begin
    update perfiles set activo = false where email = 'admin@prueba.pe';
    raise exception 'FALLO P20: se desactivo a un administrador';
  exception when raise_exception then if sqlerrm not like 'No se puede quitar%' then raise; end if; end;
end $$;
\echo 'P20 ok: administradores protegidos'

-- Kardex inmutable: ni siquiera el admin puede borrar movimientos
delete from movimientos;
reset role;
do $$ begin
  if (select count(*) from movimientos) = 0 then raise exception 'FALLO: se borraron movimientos'; end if;
end $$;
\echo 'Kardex ok: movimientos no se pueden borrar'

-- P12: usuario anónimo sin acceso
set role anon;
do $$ begin
  perform count(*) from productos;
  raise exception 'FALLO P12: anonimo leyo productos';
exception when insufficient_privilege then null; end $$;
reset role;
\echo 'P12 ok: acceso anonimo denegado'
\echo '== Todas las pruebas pasaron =='
