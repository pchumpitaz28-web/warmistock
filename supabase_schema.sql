-- =====================================================================
--  WarmiStock - Sistema de gestión de inventarios en la nube
--  Acrílicos y Metales S.A.C. - 2026
--  Base de datos: PostgreSQL (Supabase)
--
--  Cómo usar: Supabase > SQL Editor > New query > pegar todo > Run
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. TIPOS
-- ---------------------------------------------------------------------
do $$ begin
  create type rol_usuario as enum ('admin','almacen','produccion','despacho','gerencia');
exception when duplicate_object then null; end $$;

do $$ begin
  create type tipo_item as enum ('materia_prima','insumo','producto_terminado');
exception when duplicate_object then null; end $$;

do $$ begin
  create type tipo_movimiento as enum ('entrada','salida','ajuste');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------
-- 2. TABLAS
-- ---------------------------------------------------------------------

-- Perfil de cada usuario (vinculado a auth.users de Supabase)
create table if not exists public.perfiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  nombre      text not null,
  email       text,
  rol         rol_usuario not null default 'gerencia',
  area        text,
  activo      boolean not null default true,
  creado_en   timestamptz not null default now()
);

create table if not exists public.proveedores (
  id          bigserial primary key,
  nombre      text not null,
  ruc         varchar(11) unique,
  telefono    text,
  email       text,
  creado_en   timestamptz not null default now()
);

-- Materiales, insumos y productos terminados (maniquíes)
create table if not exists public.productos (
  id              bigserial primary key,
  codigo          text not null unique,
  nombre          text not null,
  tipo            tipo_item not null,
  categoria       text not null,
  unidad          text not null default 'und',
  stock_actual    numeric(12,2) not null default 0 check (stock_actual >= 0),
  stock_minimo    numeric(12,2) not null default 0 check (stock_minimo >= 0),
  costo_unitario  numeric(12,2) not null default 0 check (costo_unitario >= 0),
  ubicacion       text,
  activo          boolean not null default true,
  creado_en       timestamptz not null default now(),
  actualizado_en  timestamptz not null default now()
);

-- Movimientos de inventario (kardex). Son INMUTABLES: no se editan ni borran.
create table if not exists public.movimientos (
  id              bigserial primary key,
  producto_id     bigint not null references public.productos(id),
  tipo            tipo_movimiento not null,
  cantidad        numeric(12,2) not null,      -- entrada/salida: > 0 ; ajuste: +/- diferencia
  stock_anterior  numeric(12,2),
  stock_nuevo     numeric(12,2),
  motivo          text not null,
  area            text,                         -- área destino/origen (Producción, Despacho...)
  referencia      text,                         -- N° guía, orden de producción, factura...
  proveedor_id    bigint references public.proveedores(id),
  usuario_id      uuid references public.perfiles(id) default auth.uid(),
  creado_en       timestamptz not null default now(),
  constraint chk_cantidad check (
    (tipo in ('entrada','salida') and cantidad > 0) or (tipo = 'ajuste' and cantidad <> 0)
  )
);

-- Economía (v3): precio de venta de cada producto y costo de cada movimiento.
--  * productos.precio_venta: precio de lista de los productos terminados.
--  * movimientos.costo_unitario: en una ENTRADA es el costo de compra (actualiza el costo
--    promedio del material); en salidas y ajustes guarda el costo vigente para valorizarlas.
alter table public.productos   add column if not exists precio_venta   numeric(12,2) not null default 0;
alter table public.movimientos add column if not exists costo_unitario numeric(12,2);
do $$ begin
  alter table public.productos add constraint chk_precio_venta check (precio_venta >= 0);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.movimientos add constraint chk_mov_costo check (costo_unitario is null or costo_unitario >= 0);
exception when duplicate_object then null; end $$;

create index if not exists idx_mov_producto on public.movimientos(producto_id, creado_en);
create index if not exists idx_mov_fecha    on public.movimientos(creado_en desc);

-- Cuentas que el administrador autorizó a crear (el registro libre está bloqueado)
create table if not exists public.usuarios_autorizados (
  email          text primary key check (email = lower(email)),
  nombre         text not null,
  rol            rol_usuario not null,
  area           text,
  usado          boolean not null default false,
  usado_en       timestamptz,
  autorizado_por uuid default auth.uid(),
  creado_en      timestamptz not null default now()
);

-- Auditoría de cambios en el catálogo de productos
create table if not exists public.auditoria (
  id          bigserial primary key,
  tabla       text not null,
  accion      text not null,
  registro_id bigint,
  datos_antes jsonb,
  datos_despues jsonb,
  usuario_id  uuid default auth.uid(),
  creado_en   timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- 3. FUNCIONES Y TRIGGERS
-- ---------------------------------------------------------------------

-- Rol del usuario conectado
create or replace function public.mi_rol()
returns rol_usuario
language sql stable security definer set search_path = public
as $$
  select rol from public.perfiles where id = auth.uid() and activo;
$$;

-- Crea el perfil al registrarse.
--  * Si todavía no hay usuarios, el primero se registra como administrador (configuración inicial).
--  * Después, SOLO se aceptan cuentas que el administrador haya autorizado antes en
--    public.usuarios_autorizados (con su rol y área). Cualquier otro registro se rechaza.
create or replace function public.crear_perfil()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare a public.usuarios_autorizados;
begin
  if not exists (select 1 from public.perfiles) then
    insert into public.perfiles (id, nombre, email, rol, area)
    values (new.id, coalesce(new.raw_user_meta_data->>'nombre', split_part(new.email,'@',1)), new.email, 'admin', 'Administración');
    return new;
  end if;

  select * into a from public.usuarios_autorizados
   where email = lower(new.email) and not usado
   for update;
  if not found then
    raise exception 'Registro no autorizado: solo el administrador puede crear usuarios';
  end if;

  insert into public.perfiles (id, nombre, email, rol, area)
  values (new.id, a.nombre, new.email, a.rol, a.area);
  update public.usuarios_autorizados set usado = true, usado_en = now() where email = a.email;
  return new;
end $$;

drop trigger if exists trg_crear_perfil on auth.users;
create trigger trg_crear_perfil
  after insert on auth.users
  for each row execute function public.crear_perfil();

-- Actualiza el stock automáticamente con cada movimiento
-- (bloquea la fila del producto para evitar errores con usuarios simultáneos)
create or replace function public.aplicar_movimiento()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare
  v_stock numeric(12,2);
  v_nuevo numeric(12,2);
  v_costo numeric(12,2);
  v_tipo  tipo_item;
begin
  select stock_actual, costo_unitario, tipo into v_stock, v_costo, v_tipo
  from public.productos where id = new.producto_id and activo
  for update;

  if not found then
    raise exception 'El producto no existe o está inactivo';
  end if;

  v_nuevo := case new.tipo
               when 'entrada' then v_stock + new.cantidad
               when 'salida'  then v_stock - new.cantidad
               else v_stock + new.cantidad      -- ajuste (puede ser negativo)
             end;

  if v_nuevo < 0 then
    raise exception 'Stock insuficiente: disponible %, solicitado %', v_stock, abs(new.cantidad);
  end if;

  new.stock_anterior := v_stock;
  new.stock_nuevo    := v_nuevo;
  new.creado_en      := now();
  if auth.uid() is not null then
    new.usuario_id := auth.uid();   -- no se puede registrar a nombre de otro usuario
  end if;

  -- Costo: una compra de material actualiza el costo promedio ponderado;
  -- cualquier otro movimiento se valoriza con el costo vigente.
  if new.tipo = 'entrada' and new.costo_unitario is not null and v_tipo <> 'producto_terminado' then
    v_costo := case when v_stock + new.cantidad > 0
                    then round((v_stock * coalesce(v_costo,0) + new.cantidad * new.costo_unitario) / (v_stock + new.cantidad), 2)
                    else new.costo_unitario end;
  elsif new.costo_unitario is null then
    new.costo_unitario := v_costo;
  end if;

  update public.productos
     set stock_actual = v_nuevo, costo_unitario = v_costo, actualizado_en = now()
   where id = new.producto_id;

  return new;
end $$;

drop trigger if exists trg_aplicar_movimiento on public.movimientos;
create trigger trg_aplicar_movimiento
  before insert on public.movimientos
  for each row execute function public.aplicar_movimiento();

-- El stock solo cambia mediante movimientos (no editando el producto)
create or replace function public.proteger_stock()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'INSERT' then
    new.stock_actual := 0;   -- el stock inicial se carga con un movimiento de entrada
  elsif new.stock_actual is distinct from old.stock_actual
        and current_setting('warmistock.permitir_stock', true) is distinct from 'on'
        and pg_trigger_depth() < 2 then
    new.stock_actual := old.stock_actual;
  end if;
  new.actualizado_en := now();
  return new;
end $$;

drop trigger if exists trg_proteger_stock on public.productos;
create trigger trg_proteger_stock
  before insert or update on public.productos
  for each row execute function public.proteger_stock();

-- Auditoría del catálogo
create or replace function public.auditar_productos()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  -- los cambios de stock ya quedan en el kardex; no se duplican aquí
  if tg_op = 'UPDATE' and (to_jsonb(new) - 'stock_actual' - 'actualizado_en')
                        = (to_jsonb(old) - 'stock_actual' - 'actualizado_en') then
    return new;
  end if;
  insert into public.auditoria (tabla, accion, registro_id, datos_antes, datos_despues)
  values ('productos', tg_op,
          coalesce(new.id, old.id),
          case when tg_op <> 'INSERT' then to_jsonb(old) end,
          case when tg_op <> 'DELETE' then to_jsonb(new) end);
  return coalesce(new, old);
end $$;

drop trigger if exists trg_auditar_productos on public.productos;
create trigger trg_auditar_productos
  after insert or update or delete on public.productos
  for each row execute function public.auditar_productos();

-- Inventario físico: registra el conteo real y genera el ajuste por la diferencia
create or replace function public.registrar_conteo(p_producto_id bigint, p_cantidad_contada numeric, p_observacion text default null)
returns public.movimientos
language plpgsql
set search_path = public
as $$
declare
  v_stock numeric(12,2);
  v_mov   public.movimientos;
begin
  if p_cantidad_contada < 0 then
    raise exception 'La cantidad contada no puede ser negativa';
  end if;
  select stock_actual into v_stock from public.productos where id = p_producto_id;
  if not found then raise exception 'Producto no encontrado'; end if;
  if p_cantidad_contada = v_stock then
    return null;   -- sin diferencias
  end if;
  insert into public.movimientos (producto_id, tipo, cantidad, motivo, referencia)
  values (p_producto_id, 'ajuste', p_cantidad_contada - v_stock,
          'Inventario físico' || coalesce(': ' || p_observacion, ''), 'CONTEO')
  returning * into v_mov;
  return v_mov;
end $$;

-- ---------------------------------------------------------------------
-- 4. VISTAS (respetan la seguridad del usuario que consulta)
-- ---------------------------------------------------------------------
create or replace view public.v_movimientos with (security_invoker = true) as
select m.id, m.creado_en, m.tipo, m.cantidad, m.stock_anterior, m.stock_nuevo,
       m.motivo, m.area, m.referencia,
       p.id as producto_id, p.codigo, p.nombre as producto, p.unidad, p.tipo as tipo_item,
       pr.nombre as proveedor,
       u.nombre as usuario,
       m.costo_unitario
from public.movimientos m
join public.productos p on p.id = m.producto_id
left join public.proveedores pr on pr.id = m.proveedor_id
left join public.perfiles u on u.id = m.usuario_id;

create or replace view public.v_stock_bajo with (security_invoker = true) as
select id, codigo, nombre, tipo, categoria, unidad, stock_actual, stock_minimo, ubicacion
from public.productos
where activo and stock_actual <= stock_minimo;

grant select on public.v_movimientos, public.v_stock_bajo to authenticated;

-- ---------------------------------------------------------------------
-- 5. SEGURIDAD: Row Level Security por rol
-- ---------------------------------------------------------------------
alter table public.perfiles    enable row level security;
alter table public.proveedores enable row level security;
alter table public.productos   enable row level security;
alter table public.movimientos enable row level security;
alter table public.auditoria   enable row level security;

-- Nadie anónimo accede a nada
revoke all on public.perfiles, public.proveedores, public.productos,
              public.movimientos, public.auditoria from anon;

-- PERFILES
drop policy if exists perfiles_select on public.perfiles;
create policy perfiles_select on public.perfiles
  for select to authenticated using (true);

drop policy if exists perfiles_update on public.perfiles;
create policy perfiles_update on public.perfiles
  for update to authenticated
  using (public.mi_rol() = 'admin') with check (public.mi_rol() = 'admin');

-- Protección de administradores (v3): desde la aplicación nadie puede quitarle el rol
-- ni desactivar a un administrador, ni dejar el sistema sin administradores activos.
-- (Desde el SQL Editor de Supabase, como dueño del proyecto, sí se puede si hiciera falta.)
create or replace function public.proteger_admins()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if old.rol = 'admin' and (new.rol <> 'admin' or not new.activo) then
    raise exception 'No se puede quitar el rol ni desactivar a un administrador desde la aplicación';
  end if;
  if old.id = auth.uid() and (new.rol <> old.rol or new.activo <> old.activo) then
    raise exception 'No puedes cambiar tu propio rol ni desactivarte';
  end if;
  return new;
end $$;
drop trigger if exists trg_proteger_admins on public.perfiles;
create trigger trg_proteger_admins before update on public.perfiles
  for each row execute function public.proteger_admins();

-- PROVEEDORES
drop policy if exists prov_select on public.proveedores;
create policy prov_select on public.proveedores
  for select to authenticated using (public.mi_rol() is not null);

drop policy if exists prov_write on public.proveedores;
create policy prov_write on public.proveedores
  for all to authenticated
  using (public.mi_rol() in ('admin','almacen'))
  with check (public.mi_rol() in ('admin','almacen'));

-- PRODUCTOS
drop policy if exists prod_select on public.productos;
create policy prod_select on public.productos
  for select to authenticated using (public.mi_rol() is not null);

drop policy if exists prod_insert on public.productos;
create policy prod_insert on public.productos
  for insert to authenticated with check (public.mi_rol() in ('admin','almacen'));

drop policy if exists prod_update on public.productos;
create policy prod_update on public.productos
  for update to authenticated
  using (public.mi_rol() in ('admin','almacen'))
  with check (public.mi_rol() in ('admin','almacen'));

drop policy if exists prod_delete on public.productos;
create policy prod_delete on public.productos
  for delete to authenticated using (public.mi_rol() = 'admin');

-- MOVIMIENTOS (solo se leen y se crean; nunca se editan ni se borran)
drop policy if exists mov_select on public.movimientos;
create policy mov_select on public.movimientos
  for select to authenticated using (public.mi_rol() is not null);

drop policy if exists mov_insert on public.movimientos;
create policy mov_insert on public.movimientos
  for insert to authenticated with check (
    case tipo
      when 'entrada' then public.mi_rol() in ('admin','almacen')
                       or (public.mi_rol() = 'produccion'
                           and exists (select 1 from public.productos p where p.id = producto_id and p.tipo = 'producto_terminado'))
      when 'salida'  then public.mi_rol() in ('admin','almacen','produccion','despacho')
      when 'ajuste'  then public.mi_rol() in ('admin','almacen')
    end
  );

-- AUDITORÍA
drop policy if exists aud_select on public.auditoria;
create policy aud_select on public.auditoria
  for select to authenticated using (public.mi_rol() in ('admin','gerencia'));

-- =====================================================================
-- 5B. PEDIDOS, DESPACHO, CARGA Y MAPA DEL ALMACÉN
-- =====================================================================
do $$ begin
  create type estado_pedido as enum ('registrado','en_produccion','terminado','despachado','anulado');
exception when duplicate_object then null; end $$;
do $$ begin
  create type estado_carga as enum ('en_carga','en_ruta','completada');
exception when duplicate_object then null; end $$;
do $$ begin
  create type tipo_inventario as enum ('materias_insumos','productos_terminados','despacho','carga');
exception when duplicate_object then null; end $$;

-- Ubicaciones físicas (alimentan el mapa del almacén). x, y, ancho, alto en una cuadrícula de 100 × 60.
create table if not exists public.ubicaciones (
  codigo      text primary key,
  nombre      text not null,
  inventario  tipo_inventario not null,
  x int not null, y int not null, ancho int not null, alto int not null
);

-- Pedidos de fabricación (p. ej. 100 maniquíes con ciertas características)
create table if not exists public.pedidos (
  id              bigserial primary key,
  codigo          text unique,
  cliente         text not null,
  producto_tipo   text not null,                 -- Maniquí femenino, Figura de alpaca, Bastón navideño...
  producto_id     bigint references public.productos(id),   -- producto terminado del catálogo (opcional)
  modelo          text,
  color           text,
  caracteristicas text,
  cantidad        integer not null check (cantidad > 0),
  fecha_entrega   date,
  detalles        text,
  foto_path       text,                          -- ruta en Storage (bucket "pedidos")
  estado          estado_pedido not null default 'registrado',
  creado_por      uuid references public.perfiles(id) default auth.uid(),
  creado_en       timestamptz not null default now(),
  actualizado_en  timestamptz not null default now()
);

-- Cargas al vehículo de transporte
create table if not exists public.cargas (
  id              bigserial primary key,
  codigo          text unique,
  vehiculo_placa  text not null,
  conductor       text,
  destino         text,
  fecha           date not null default current_date,
  estado          estado_carga not null default 'en_carga',
  creado_por      uuid references public.perfiles(id) default auth.uid(),
  creado_en       timestamptz not null default now(),
  salida_en       timestamptz
);

-- Despachos: cada uno es un bulto embalado con su ticket identificador
create table if not exists public.despachos (
  id              bigserial primary key,
  codigo          text unique,                   -- ticket: TKT-00001
  pedido_id       bigint references public.pedidos(id),
  producto_id     bigint not null references public.productos(id),
  tipo_producto   text not null,
  modelo          text,
  color           text,
  cantidad        numeric(12,2) not null check (cantidad > 0),
  destino         text not null,
  cliente         text,
  bultos          integer not null default 1 check (bultos > 0),
  observaciones   text,
  carga_id        bigint references public.cargas(id),
  cargado         boolean not null default false,
  cargado_por     uuid references public.perfiles(id),
  cargado_en      timestamptz,
  creado_por      uuid references public.perfiles(id) default auth.uid(),
  creado_en       timestamptz not null default now()
);
create index if not exists idx_desp_carga on public.despachos(carga_id);

-- Economía (v3): precio acordado en el pedido y "foto" de precio y costo en cada despacho
alter table public.pedidos   add column if not exists precio_unitario numeric(12,2);
alter table public.despachos add column if not exists precio_unitario numeric(12,2);
alter table public.despachos add column if not exists costo_unitario  numeric(12,2);
do $$ begin
  alter table public.pedidos add constraint chk_ped_precio check (precio_unitario is null or precio_unitario >= 0);
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.despachos add constraint chk_desp_precio check ((precio_unitario is null or precio_unitario >= 0) and (costo_unitario is null or costo_unitario >= 0));
exception when duplicate_object then null; end $$;

-- Códigos legibles
create or replace function public.asignar_codigo()
returns trigger language plpgsql as $$
begin
  new.codigo := tg_argv[0] || '-' || lpad(new.id::text, 5, '0');
  return new;
end $$;
drop trigger if exists trg_codigo_pedido on public.pedidos;
create trigger trg_codigo_pedido before insert on public.pedidos for each row execute function public.asignar_codigo('PED');
drop trigger if exists trg_codigo_carga on public.cargas;
create trigger trg_codigo_carga before insert on public.cargas for each row execute function public.asignar_codigo('CRG');

-- Al crear un despacho: ticket + salida automática del producto terminado (valida stock)
create or replace function public.registrar_despacho()
returns trigger language plpgsql set search_path = public as $$
declare v_tipo tipo_item; v_costo numeric(12,2); v_precio numeric(12,2); v_ped numeric(12,2);
begin
  select tipo, costo_unitario, precio_venta into v_tipo, v_costo, v_precio from public.productos where id = new.producto_id;
  if v_tipo is distinct from 'producto_terminado' then
    raise exception 'Solo se despachan productos terminados';
  end if;
  -- Se guarda el costo y el precio de ese momento (si luego cambian, la venta no se altera)
  new.costo_unitario := v_costo;
  if new.precio_unitario is null then
    if new.pedido_id is not null then select precio_unitario into v_ped from public.pedidos where id = new.pedido_id; end if;
    new.precio_unitario := coalesce(v_ped, v_precio);
  end if;
  new.codigo := 'TKT-' || lpad(new.id::text, 5, '0');
  new.cargado := false; new.cargado_por := null; new.cargado_en := null;
  insert into public.movimientos (producto_id, tipo, cantidad, motivo, area, referencia)
  values (new.producto_id, 'salida', new.cantidad,
          'Despacho a ' || new.destino || coalesce(' (' || new.cliente || ')', ''), 'Despacho', new.codigo);
  return new;
end $$;
drop trigger if exists trg_registrar_despacho on public.despachos;
create trigger trg_registrar_despacho before insert on public.despachos for each row execute function public.registrar_despacho();

-- Si se completa la cantidad del pedido, el pedido pasa a "despachado"
create or replace function public.cerrar_pedido_despachado()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.pedido_id is not null and
     (select coalesce(sum(cantidad),0) from public.despachos where pedido_id = new.pedido_id)
       >= (select cantidad from public.pedidos where id = new.pedido_id) then
    update public.pedidos set estado = 'despachado', actualizado_en = now() where id = new.pedido_id;
  end if;
  return null;
end $$;
drop trigger if exists trg_cerrar_pedido on public.despachos;
create trigger trg_cerrar_pedido after insert on public.despachos for each row execute function public.cerrar_pedido_despachado();

-- Un despacho no cambia de producto ni de cantidad; el check de carga registra quién y cuándo
create or replace function public.controlar_despacho()
returns trigger language plpgsql set search_path = public as $$
begin
  if new.producto_id <> old.producto_id or new.cantidad <> old.cantidad or new.codigo <> old.codigo
     or new.precio_unitario is distinct from old.precio_unitario or new.costo_unitario is distinct from old.costo_unitario then
    raise exception 'El ticket no se puede modificar: anule y registre un nuevo despacho';
  end if;
  if new.cargado and not old.cargado then
    if new.carga_id is null then raise exception 'Asigne el ticket a una carga antes de marcarlo'; end if;
    new.cargado_por := auth.uid(); new.cargado_en := now();
  elsif not new.cargado then
    new.cargado_por := null; new.cargado_en := null;
  end if;
  return new;
end $$;
drop trigger if exists trg_controlar_despacho on public.despachos;
create trigger trg_controlar_despacho before update on public.despachos for each row execute function public.controlar_despacho();

-- El vehículo no puede salir con bultos pendientes de carga
create or replace function public.controlar_salida_carga()
returns trigger language plpgsql set search_path = public as $$
declare pend int;
begin
  if new.estado = 'en_ruta' and old.estado = 'en_carga' then
    select count(*) into pend from public.despachos where carga_id = new.id and not cargado;
    if pend > 0 then raise exception 'Faltan % bulto(s) por cargar', pend; end if;
    if not exists (select 1 from public.despachos where carga_id = new.id) then
      raise exception 'La carga no tiene tickets asignados';
    end if;
    new.salida_en := now();
  end if;
  return new;
end $$;
drop trigger if exists trg_controlar_carga on public.cargas;
create trigger trg_controlar_carga before update on public.cargas for each row execute function public.controlar_salida_carga();

-- Para la pantalla de inicio: ¿falta crear el primer administrador?
create or replace function public.requiere_configuracion_inicial()
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.perfiles);
$$;
grant execute on function public.requiere_configuracion_inicial() to anon, authenticated;

-- RLS de las nuevas tablas
alter table public.usuarios_autorizados enable row level security;
alter table public.ubicaciones enable row level security;
alter table public.pedidos     enable row level security;
alter table public.cargas      enable row level security;
alter table public.despachos   enable row level security;
revoke all on public.usuarios_autorizados, public.ubicaciones, public.pedidos, public.cargas, public.despachos from anon;

drop policy if exists aut_admin on public.usuarios_autorizados;
create policy aut_admin on public.usuarios_autorizados for all to authenticated
  using (public.mi_rol() = 'admin') with check (public.mi_rol() = 'admin');

drop policy if exists ubi_select on public.ubicaciones;
create policy ubi_select on public.ubicaciones for select to authenticated using (public.mi_rol() is not null);
drop policy if exists ubi_admin on public.ubicaciones;
create policy ubi_admin on public.ubicaciones for all to authenticated
  using (public.mi_rol() = 'admin') with check (public.mi_rol() = 'admin');

drop policy if exists ped_select on public.pedidos;
create policy ped_select on public.pedidos for select to authenticated using (public.mi_rol() is not null);
drop policy if exists ped_insert on public.pedidos;
create policy ped_insert on public.pedidos for insert to authenticated with check (public.mi_rol() in ('admin','despacho'));
drop policy if exists ped_update on public.pedidos;
create policy ped_update on public.pedidos for update to authenticated
  using (public.mi_rol() in ('admin','despacho','produccion')) with check (public.mi_rol() in ('admin','despacho','produccion'));

drop policy if exists car_select on public.cargas;
create policy car_select on public.cargas for select to authenticated using (public.mi_rol() is not null);
drop policy if exists car_write on public.cargas;
create policy car_write on public.cargas for insert to authenticated with check (public.mi_rol() in ('admin','almacen','despacho'));
drop policy if exists car_update on public.cargas;
create policy car_update on public.cargas for update to authenticated
  using (public.mi_rol() in ('admin','almacen','despacho')) with check (public.mi_rol() in ('admin','almacen','despacho'));

drop policy if exists des_select on public.despachos;
create policy des_select on public.despachos for select to authenticated using (public.mi_rol() is not null);
drop policy if exists des_insert on public.despachos;
create policy des_insert on public.despachos for insert to authenticated with check (public.mi_rol() in ('admin','almacen','despacho'));
drop policy if exists des_update on public.despachos;
create policy des_update on public.despachos for update to authenticated
  using (public.mi_rol() in ('admin','almacen','despacho')) with check (public.mi_rol() in ('admin','almacen','despacho'));

-- Fotos de referencia de los pedidos (Supabase Storage, bucket privado)
do $$ begin
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('pedidos', 'pedidos', false, 5242880, array['image/jpeg','image/png','image/webp'])
  on conflict (id) do nothing;

  drop policy if exists "pedidos_fotos_leer" on storage.objects;
  create policy "pedidos_fotos_leer" on storage.objects for select to authenticated
    using (bucket_id = 'pedidos' and public.mi_rol() is not null);
  drop policy if exists "pedidos_fotos_subir" on storage.objects;
  create policy "pedidos_fotos_subir" on storage.objects for insert to authenticated
    with check (bucket_id = 'pedidos' and public.mi_rol() in ('admin','despacho'));
exception when undefined_table or invalid_schema_name then
  raise notice 'Storage no disponible en este entorno (solo pruebas locales)';
end $$;

-- Tiempo real: todos los usuarios ven los cambios de stock al instante
do $$ declare t text; begin
  foreach t in array array['productos','movimientos','pedidos','despachos','cargas'] loop
    begin execute format('alter publication supabase_realtime add table public.%I', t);
    exception when others then null; end;   -- ya agregada o sin Realtime (pruebas locales)
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 6. DATOS DE EJEMPLO
-- ---------------------------------------------------------------------
insert into public.proveedores (nombre, ruc, telefono, email) values
  ('Fibras y Resinas del Perú S.A.C.',      '20512345671', '01 4567890', 'ventas@fibrasyresinas.pe'),
  ('Pinturas Industriales Lima E.I.R.L.',   '20698765432', '01 3216549', 'pedidos@pinturaslima.pe'),
  ('Química Andina S.A.',                    '20455566677', '01 7894561', 'contacto@quimicaandina.pe')
on conflict (ruc) do nothing;

-- Distribución del almacén (simulación; ajustar a la planta real)
insert into public.ubicaciones (codigo, nombre, inventario, x, y, ancho, alto) values
  ('A1', 'Estante A1 · Fibra de vidrio',      'materias_insumos',     3,  8, 15, 10),
  ('A2', 'Estante A2 · Resina',               'materias_insumos',    21,  8, 15, 10),
  ('A3', 'Estante A3 · Silicona',             'materias_insumos',    39,  8, 15, 10),
  ('B1', 'Estante B1 · Pintura duco',         'materias_insumos',     3, 24, 15, 10),
  ('B2', 'Estante B2 · Brochas y lijas',      'materias_insumos',    21, 24, 15, 10),
  ('C1', 'Estante C1 · Embalaje',             'materias_insumos',    39, 24, 15, 10),
  ('V1', 'Vitrina V1 · Maniquíes',            'productos_terminados', 62,  8, 16, 10),
  ('V2', 'Vitrina V2 · Exhibidores de joyas', 'productos_terminados', 81,  8, 16, 10),
  ('V3', 'Vitrina V3 · Decoración',           'productos_terminados', 62, 22, 16, 10),
  ('V4', 'Vitrina V4 · Figuras de animales',  'productos_terminados', 81, 22, 16, 10),
  ('V5', 'Vitrina V5 · Navidad',              'productos_terminados', 62, 36, 16, 10),
  ('V6', 'Vitrina V6 · Personajes',           'productos_terminados', 81, 36, 16, 10),
  ('DES', 'Área de despacho · embalaje y tickets', 'despacho',        3, 44, 51, 13),
  ('CAR', 'Zona de carga · vehículo',          'carga',               62, 50, 35,  8)
on conflict (codigo) do nothing;

insert into public.productos (codigo, nombre, tipo, categoria, unidad, stock_minimo, costo_unitario, ubicacion) values
  -- Materias primas
  ('MP-FIB-001', 'Fibra de vidrio mat 450',                 'materia_prima', 'Fibra de vidrio', 'kg',  80, 12.80, 'A1'),
  ('MP-FIB-002', 'Fibra de vidrio roving',                  'materia_prima', 'Fibra de vidrio', 'kg',  40, 14.50, 'A1'),
  ('MP-RES-001', 'Resina poliéster de uso general',         'materia_prima', 'Resina',          'kg', 100, 16.50, 'A2'),
  ('MP-SIL-001', 'Silicona para moldes',                    'materia_prima', 'Silicona',        'kg',  20, 68.00, 'A3'),
  -- Insumos
  ('IN-PIN-001', 'Pintura duco blanco',                     'insumo', 'Pintura duco', 'gal',  10,  85.00, 'B1'),
  ('IN-PIN-002', 'Pintura duco negro',                      'insumo', 'Pintura duco', 'gal',   8,  85.00, 'B1'),
  ('IN-PIN-003', 'Pintura duco dorado',                     'insumo', 'Pintura duco', 'gal',   6,  98.00, 'B1'),
  ('IN-BRO-001', 'Brocha de 2"',                            'insumo', 'Brochas',      'und',  30,   6.50, 'B2'),
  ('IN-BRO-002', 'Brocha de 4"',                            'insumo', 'Brochas',      'und',  20,  11.00, 'B2'),
  ('IN-LIJ-001', 'Lija al agua N° 150',                     'insumo', 'Lijas',        'pliego', 150, 2.00, 'B2'),
  ('IN-LIJ-002', 'Lija al agua N° 400',                     'insumo', 'Lijas',        'pliego', 150, 2.20, 'B2'),
  ('IN-EMB-001', 'Plástico de burbujas (rollo 1.2 × 100 m)', 'insumo', 'Embalaje',    'rollo',  4, 95.00, 'C1'),
  ('IN-EMB-002', 'Caja de cartón grande',                   'insumo', 'Embalaje',     'und',  40,   9.50, 'C1'),
  ('IN-EMB-003', 'Caja de cartón mediana',                  'insumo', 'Embalaje',     'und',  40,   6.80, 'C1'),
  ('IN-EMB-004', 'Cinta de embalaje',                       'insumo', 'Embalaje',     'und',  24,   4.50, 'C1'),
  ('IN-EMB-005', 'Etiquetas para tickets (rollo)',          'insumo', 'Embalaje',     'rollo',  5, 18.00, 'C1'),
  -- Productos terminados (vitrina)
  ('PT-MAN-001', 'Maniquí femenino Warmi cuerpo entero',    'producto_terminado', 'Maniquíes',           'und',  5, 420.00, 'V1'),
  ('PT-MAN-002', 'Maniquí masculino Warmi cuerpo entero',   'producto_terminado', 'Maniquíes',           'und',  5, 460.00, 'V1'),
  ('PT-MAN-003', 'Maniquí infantil Warmi 6 años',           'producto_terminado', 'Maniquíes',           'und',  4, 290.00, 'V1'),
  ('PT-JOY-001', 'Exhibidor de joyas tipo cuello',          'producto_terminado', 'Exhibidores de joyas','und', 10,  75.00, 'V2'),
  ('PT-DEC-001', 'Jarrón decorativo 60 cm',                 'producto_terminado', 'Decoración',          'und',  6, 120.00, 'V3'),
  ('PT-DEC-002', 'Copa decorativa 80 cm',                   'producto_terminado', 'Decoración',          'und',  4, 150.00, 'V3'),
  ('PT-ANI-001', 'Figura de alpaca 1 m',                    'producto_terminado', 'Figuras de animales', 'und',  4, 380.00, 'V4'),
  ('PT-ANI-002', 'Figura de perro sentado',                 'producto_terminado', 'Figuras de animales', 'und',  4, 260.00, 'V4'),
  ('PT-ANI-003', 'Figura de tortuga',                       'producto_terminado', 'Figuras de animales', 'und',  4, 210.00, 'V4'),
  ('PT-NAV-001', 'Bastón navideño 3 m',                     'producto_terminado', 'Navidad',             'und',  6, 650.00, 'V5'),
  ('PT-NAV-002', 'Guirnalda navideña 1 m de diámetro',      'producto_terminado', 'Navidad',             'und',  6, 340.00, 'V5'),
  ('PT-PER-001', 'Figura de personaje animado 1.2 m',       'producto_terminado', 'Personajes',          'und',  3, 720.00, 'V6')
on conflict (codigo) do nothing;

-- Bases creadas con la versión anterior: asignar la ubicación del mapa a los ítems de ejemplo
update public.productos p set ubicacion = case
    when p.codigo like 'MP-FIB%' then 'A1' when p.codigo like 'MP-RES%' then 'A2' when p.codigo like 'MP-SIL%' then 'A3'
    when p.codigo like 'IN-PIN%' then 'B1' when p.codigo like 'IN-BRO%' or p.codigo like 'IN-LIJ%' then 'B2' when p.codigo like 'IN-EMB%' then 'C1'
    when p.codigo like 'PT-MAN%' then 'V1' when p.codigo like 'PT-JOY%' then 'V2' when p.codigo like 'PT-DEC%' then 'V3'
    when p.codigo like 'PT-ANI%' then 'V4' when p.codigo like 'PT-NAV%' then 'V5' when p.codigo like 'PT-PER%' then 'V6' end
 where (p.ubicacion is null or p.ubicacion not in (select codigo from public.ubicaciones))
   and p.codigo ~ '^(MP-(FIB|RES|SIL)|IN-(PIN|BRO|LIJ|EMB)|PT-(MAN|JOY|DEC|ANI|NAV|PER))';

-- Precios de venta DE EJEMPLO para los productos de ejemplo (reemplácelos por los reales)
update public.productos p set precio_venta = v.precio
from (values ('PT-MAN-001',690),('PT-MAN-002',750),('PT-MAN-003',480),('PT-JOY-001',130),('PT-DEC-001',210),('PT-DEC-002',260),
             ('PT-ANI-001',620),('PT-ANI-002',430),('PT-ANI-003',340),('PT-NAV-001',1050),('PT-NAV-002',560),('PT-PER-001',1150)) as v(codigo, precio)
where p.codigo = v.codigo and p.precio_venta = 0;

-- Inventario inicial (solo para ítems de ejemplo que aún no tienen movimientos)
insert into public.movimientos (producto_id, tipo, cantidad, motivo, referencia)
select p.id, 'entrada', v.cant, 'Inventario inicial (migración desde Excel)', 'INICIAL'
from (values
  ('MP-FIB-001', 220), ('MP-FIB-002', 35),  ('MP-RES-001', 90),  ('MP-SIL-001', 26),
  ('IN-PIN-001', 14),  ('IN-PIN-002', 5),   ('IN-PIN-003', 9),   ('IN-BRO-001', 48),
  ('IN-BRO-002', 25),  ('IN-LIJ-001', 400), ('IN-LIJ-002', 320), ('IN-EMB-001', 9),
  ('IN-EMB-002', 120), ('IN-EMB-003', 35),  ('IN-EMB-004', 60),  ('IN-EMB-005', 12),
  ('PT-MAN-001', 18),  ('PT-MAN-002', 11),  ('PT-MAN-003', 7),   ('PT-JOY-001', 40),
  ('PT-DEC-001', 12),  ('PT-DEC-002', 3),   ('PT-ANI-001', 6),   ('PT-ANI-002', 9),
  ('PT-ANI-003', 8),   ('PT-NAV-001', 14),  ('PT-NAV-002', 20),  ('PT-PER-001', 2)
) as v(codigo, cant)
join public.productos p on p.codigo = v.codigo
where not exists (select 1 from public.movimientos m where m.producto_id = p.id);

-- Pedidos, carga y despachos de ejemplo (solo si aún no hay pedidos)
do $$
declare c bigint;
begin
  if exists (select 1 from public.pedidos) then return; end if;
  insert into public.pedidos (cliente, producto_tipo, producto_id, modelo, color, caracteristicas, cantidad, fecha_entrega, detalles, estado) values
    ('Tiendas Moda Lima', 'Maniquí femenino', (select id from public.productos where codigo='PT-MAN-001'), 'Warmi', 'Negro mate',
     'Cuerpo entero, pose casual, base de vidrio templado', 100, current_date + 45, 'Entrega en dos partes de 50 unidades', 'en_produccion'),
    ('Centro Comercial Plaza Sur', 'Bastón navideño', (select id from public.productos where codigo='PT-NAV-001'), '3 m', 'Rojo y blanco',
     'Acabado brillante, base reforzada', 6, current_date + 7, 'Instalación en el atrio principal', 'terminado'),
    ('Boutique Talca', 'Maniquí femenino', (select id from public.productos where codigo='PT-MAN-001'), 'Warmi', 'Negro',
     'Cuerpo entero', 2, current_date + 3, 'Embalar con doble capa de burbujas', 'terminado');
  begin  -- los despachos de ejemplo solo se crean si hay stock suficiente
  insert into public.cargas (vehiculo_placa, conductor, destino) values ('ABC-123', 'Conductor de ejemplo', 'Talca y Lima') returning id into c;
  insert into public.despachos (pedido_id, producto_id, tipo_producto, modelo, color, cantidad, destino, cliente, bultos, carga_id)
  select id, producto_id, producto_tipo, modelo, color, cantidad,
         case when cliente = 'Boutique Talca' then 'Talca' else 'Lima – C.C. Plaza Sur' end, cliente,
         case when cliente = 'Boutique Talca' then 2 else 6 end, c
    from public.pedidos where estado = 'terminado' order by id;
  exception when others then
    raise notice 'Despachos de ejemplo omitidos: %', sqlerrm;
  end;
end $$;

-- Que la API de Supabase vea de inmediato las tablas nuevas
notify pgrst, 'reload schema';
