-- ==========================================================================
-- ORIGINALFADE · Turnos que se confirman solos
-- Una sola agenda para la web, el panel y (más adelante) el bot de WhatsApp.
--
--  · bookings        → los turnos reservados (con nombre y teléfono: privados)
--  · busy_slots()    → lo que la web puede ver: solo qué horarios están ocupados
--  · book_slot()     → reserva un turno si está libre (todo se valida acá)
--  · admin_book_slot → lo mismo, para cargar turnos desde el panel
--
-- Reglas que valida la base (no se pueden saltear desde el navegador):
--  · el servicio y el barbero existen y están activos
--  · el día está entre hoy y hoy + DIAS_MAX (en hora argentina) y no pasó
--  · el local abre ese día y el turno entra entero en el horario
--  · el turno arranca en la grilla de 45 minutos desde la apertura
--  · no se pisa con otro turno ni con un horario bloqueado en el panel
--  · un mismo teléfono tiene como máximo 2 turnos futuros
-- ==========================================================================

create extension if not exists btree_gist with schema extensions;

-- --------------------------------------------------------------------------
-- 1. Tabla de turnos
-- --------------------------------------------------------------------------
create table if not exists public.bookings (
  id            uuid primary key default gen_random_uuid(),
  barber_id     uuid not null references public.barbers(id) on delete restrict,
  service_id    uuid references public.services(id) on delete set null,
  service_name  text not null,                       -- copia, por si después cambia el servicio
  day           date not null,
  start_time    time not null,
  end_time      time not null,
  client_name   text not null check (char_length(btrim(client_name)) between 2 and 60),
  client_phone  text not null check (client_phone ~ '^[0-9]{8,15}$'),
  status        text not null default 'confirmed' check (status in ('confirmed', 'cancelled')),
  source        text not null default 'web' check (source in ('web', 'whatsapp', 'admin')),
  note          text check (note is null or char_length(note) <= 300),
  created_at    timestamptz not null default now(),
  cancelled_at  timestamptz,
  check (end_time > start_time),
  -- Dos turnos confirmados del mismo barbero nunca se pueden pisar,
  -- aunque dos personas reserven en el mismo segundo.
  constraint bookings_sin_superposicion exclude using gist (
    barber_id with =,
    tsrange(day + start_time, day + end_time) with &&
  ) where (status = 'confirmed')
);

create index if not exists bookings_day_idx on public.bookings (day);
create index if not exists bookings_phone_idx on public.bookings (client_phone) where status = 'confirmed';

alter table public.bookings enable row level security;

-- Nadie del público lee ni escribe la tabla directo: solo a través de las funciones.
revoke all on public.bookings from anon, authenticated;
grant select, update, delete on public.bookings to authenticated;

drop policy if exists "admin ve turnos" on public.bookings;
create policy "admin ve turnos" on public.bookings for select to authenticated
  using (exists (select 1 from public.admins a where a.user_id = (select auth.uid())));

drop policy if exists "admin edita turnos" on public.bookings;
create policy "admin edita turnos" on public.bookings for update to authenticated
  using (exists (select 1 from public.admins a where a.user_id = (select auth.uid())))
  with check (exists (select 1 from public.admins a where a.user_id = (select auth.uid())));

drop policy if exists "admin borra turnos" on public.bookings;
create policy "admin borra turnos" on public.bookings for delete to authenticated
  using (exists (select 1 from public.admins a where a.user_id = (select auth.uid())));

-- El panel se entera al instante de los turnos nuevos (Realtime respeta las reglas de arriba).
do $$
begin
  if not exists (select 1 from pg_publication_tables
                 where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'bookings') then
    execute 'alter publication supabase_realtime add table public.bookings';
  end if;
end $$;

-- --------------------------------------------------------------------------
-- 2. Horarios ocupados (lo único que ve el público: sin nombres ni teléfonos)
-- --------------------------------------------------------------------------
create or replace function public.busy_slots(p_from date, p_to date)
returns table (barber_id uuid, day date, start_time time, end_time time)
language sql stable security definer set search_path = '' as $$
  select b.barber_id, b.day, b.start_time, b.end_time
  from public.bookings b
  where b.status = 'confirmed'
    and b.day between p_from and least(p_to, p_from + 62)
$$;

-- --------------------------------------------------------------------------
-- 3. Reservar (núcleo compartido)
-- --------------------------------------------------------------------------
create or replace function public._book_slot(
  p_barber_id uuid,       -- null = "me da igual"
  p_service_id uuid,
  p_day date,
  p_start time,
  p_name text,
  p_phone text,
  p_source text,
  p_check_window boolean, -- el panel puede cargar turnos fuera de la ventana de días
  p_note text default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  c_dias_max   constant int := 14;   -- igual que DIAS_A_MOSTRAR en js/config.js
  c_intervalo  constant int := 45;   -- igual que INTERVALO_MIN en js/config.js
  c_max_futuros constant int := 2;   -- turnos futuros por teléfono
  v_now     timestamp := (now() at time zone 'America/Argentina/Buenos_Aires');
  v_today   date := v_now::date;
  v_svc     public.services%rowtype;
  v_hours   public.business_hours%rowtype;
  v_phone   text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  v_name    text := btrim(coalesce(p_name, ''));
  v_end     time;
  v_offset  int;
  v_barber  record;
  v_id      uuid;
begin
  -- Datos del cliente
  if char_length(v_name) < 2 or char_length(v_name) > 60 then
    return jsonb_build_object('ok', false, 'error', 'nombre');
  end if;
  if char_length(v_phone) < 8 or char_length(v_phone) > 15 then
    return jsonb_build_object('ok', false, 'error', 'telefono');
  end if;

  -- Servicio
  select * into v_svc from public.services where id = p_service_id and active;
  if not found or coalesce(v_svc.duration_min, 0) <= 0 then
    return jsonb_build_object('ok', false, 'error', 'servicio');
  end if;
  v_end := p_start + make_interval(mins => v_svc.duration_min);
  if v_end <= p_start then  -- se pasaría de medianoche
    return jsonb_build_object('ok', false, 'error', 'horario');
  end if;

  -- Día y hora
  if p_day is null or p_start is null or p_day < v_today
     or (p_day = v_today and p_start <= v_now::time) then
    return jsonb_build_object('ok', false, 'error', 'pasado');
  end if;
  if p_check_window and p_day > v_today + (c_dias_max - 1) then
    return jsonb_build_object('ok', false, 'error', 'fuera_de_rango');
  end if;

  -- Horario del local
  select * into v_hours from public.business_hours where day_of_week = extract(dow from p_day)::int;
  if p_check_window then
    if not found or v_hours.closed or v_hours.open_time is null or v_hours.close_time is null
       or p_start < v_hours.open_time or v_end > v_hours.close_time then
      return jsonb_build_object('ok', false, 'error', 'cerrado');
    end if;
    v_offset := (extract(epoch from (p_start - v_hours.open_time)) / 60)::int;
    if v_offset % c_intervalo <> 0 then
      return jsonb_build_object('ok', false, 'error', 'horario');
    end if;
  end if;

  -- Límite por teléfono (evita que alguien llene la agenda)
  if p_source <> 'admin' and (
    select count(*) from public.bookings
    where client_phone = v_phone and status = 'confirmed'
      and (day + end_time) > v_now
  ) >= c_max_futuros then
    return jsonb_build_object('ok', false, 'error', 'limite_telefono');
  end if;

  -- Barbero: el elegido, o el primero libre si es "me da igual"
  for v_barber in
    select b.id, b.name from public.barbers b
    where b.active and (p_barber_id is null or b.id = p_barber_id)
    order by b.sort_order, b.name
  loop
    -- Un candado por barbero y día: dos reservas simultáneas se ordenan en fila.
    perform pg_advisory_xact_lock(hashtextextended(v_barber.id::text || p_day::text, 0));

    continue when exists (
      select 1 from public.blocked_slots s
      where s.barber_id = v_barber.id and s.day = p_day
        and s.start_time < v_end
        and s.start_time + make_interval(mins => c_intervalo) > p_start
    );
    continue when exists (
      select 1 from public.bookings k
      where k.barber_id = v_barber.id and k.day = p_day and k.status = 'confirmed'
        and k.start_time < v_end and k.end_time > p_start
    );

    begin
      insert into public.bookings (barber_id, service_id, service_name, day, start_time, end_time,
                                   client_name, client_phone, source, note)
      values (v_barber.id, v_svc.id, v_svc.name, p_day, p_start, v_end,
              v_name, v_phone, p_source, nullif(btrim(coalesce(p_note, '')), ''))
      returning id into v_id;
    exception when exclusion_violation then
      continue;  -- lo ganó otra reserva en el mismo instante: probar el siguiente
    end;

    return jsonb_build_object(
      'ok', true, 'id', v_id,
      'barber_id', v_barber.id, 'barber_name', v_barber.name,
      'service_name', v_svc.name, 'duration_min', v_svc.duration_min,
      'day', p_day, 'start_time', to_char(p_start, 'HH24:MI'), 'end_time', to_char(v_end, 'HH24:MI')
    );
  end loop;

  if p_barber_id is not null and not exists (select 1 from public.barbers where id = p_barber_id and active) then
    return jsonb_build_object('ok', false, 'error', 'barbero');
  end if;
  return jsonb_build_object('ok', false, 'error', 'ocupado');
end $$;

revoke all on function public._book_slot(uuid, uuid, date, time, text, text, text, boolean, text) from public, anon, authenticated;

-- Para la web (y el bot): siempre con todas las reglas
create or replace function public.book_slot(
  p_barber_id uuid, p_service_id uuid, p_day date, p_start time, p_name text, p_phone text
) returns jsonb
language sql security definer set search_path = '' as $$
  select public._book_slot(p_barber_id, p_service_id, p_day, p_start, p_name, p_phone, 'web', true, null)
$$;

-- Para el panel: solo administradores; pueden cargar fuera de horario o más allá de 14 días
create or replace function public.admin_book_slot(
  p_barber_id uuid, p_service_id uuid, p_day date, p_start time, p_name text, p_phone text,
  p_note text default null, p_respect_hours boolean default true
) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.admins where user_id = (select auth.uid())) then
    return jsonb_build_object('ok', false, 'error', 'permiso');
  end if;
  return public._book_slot(p_barber_id, p_service_id, p_day, p_start, p_name, p_phone, 'admin', p_respect_hours, p_note);
end $$;

revoke all on function public.busy_slots(date, date) from public;
revoke all on function public.book_slot(uuid, uuid, date, time, text, text) from public;
revoke all on function public.admin_book_slot(uuid, uuid, date, time, text, text, text, boolean) from public;
grant execute on function public.busy_slots(date, date) to anon, authenticated;
grant execute on function public.book_slot(uuid, uuid, date, time, text, text) to anon, authenticated;
grant execute on function public.admin_book_slot(uuid, uuid, date, time, text, text, text, boolean) to authenticated;
