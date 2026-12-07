-- =====================================================================
-- CUARTO OSCURO · base de datos (Supabase)
-- Pegar entero en Supabase → SQL Editor → Run. Se puede correr de nuevo sin romper nada.
-- Todas las reglas viven acá, en el servidor: nadie las puede saltear desde el teléfono.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- Tablas ----------
create table if not exists public.events (
  slug        text primary key,
  formato     text not null default 'boda' check (formato in ('boda','fiesta')),
  nombre      text not null,
  fecha       date not null,
  hora_inicio time not null default '19:00',
  hora_fin    time not null default '06:00',
  tz          text not null default 'America/Asuncion',
  max_fotos   int  not null default 5 check (max_fotos between 1 and 36),
  modo        text not null default 'junto' check (modo in ('foto','junto')),
  horas       numeric not null default 3 check (horas between 0 and 48),
  lab         timestamp,                       -- hora local en que abre el laboratorio (modo 'junto')
  veladas     boolean not null default true,
  misiones    text[] not null default '{}',
  created_at  timestamptz not null default now()
);

create table if not exists public.guests (
  guest_id   text not null check (length(guest_id) between 6 and 40),
  evento     text not null references public.events(slug) on delete cascade,
  name       text not null check (length(name) between 1 and 40),
  email      text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$'),
  lado       text check (lado in ('a','b')),
  mision     text,
  created_at timestamptz not null default now(),
  mailed_at  timestamptz,
  primary key (evento, guest_id)
);

create table if not exists public.photos (
  id          text primary key check (length(id) between 6 and 40),
  evento      text not null references public.events(slug) on delete cascade,
  guest_id    text not null,
  path        text not null unique,
  velada      boolean not null default false,
  mision_foto boolean not null default false,
  taken_at    timestamptz not null default now(),
  ready_at    timestamptz not null,
  foreign key (evento, guest_id) references public.guests(evento, guest_id) on delete cascade
);
create index if not exists photos_evento_idx on public.photos(evento, taken_at);

-- Ajustes privados: clave de admin, Resend, dirección del sitio. Nadie desde afuera los puede leer.
create table if not exists public.settings (key text primary key, value text not null);

alter table public.events   enable row level security;
alter table public.guests   enable row level security;
alter table public.photos   enable row level security;
alter table public.settings enable row level security;
-- Sin políticas: el público no lee ni escribe tablas directo. Todo pasa por las funciones de abajo.

-- ---------- Horario del evento ----------
create or replace function public.ev_start(e public.events) returns timestamptz
language sql stable as $$ select (e.fecha + e.hora_inicio) at time zone e.tz $$;

create or replace function public.ev_end(e public.events) returns timestamptz
language sql stable as $$
  select ((e.fecha + e.hora_fin) + case when e.hora_fin <= e.hora_inicio then interval '1 day' else interval '0' end) at time zone e.tz
$$;

create or replace function public.ev_json(e public.events) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'slug', e.slug, 'formato', e.formato, 'novios', e.nombre, 'fecha', e.fecha,
    'inicio', to_char(e.hora_inicio,'HH24:MI'), 'fin', to_char(e.hora_fin,'HH24:MI'),
    'start', public.ev_start(e), 'end', public.ev_end(e),
    'maxFotos', e.max_fotos, 'modo', e.modo, 'horas', e.horas,
    'lab', case when e.lab is null then null else to_char(e.lab,'YYYY-MM-DD"T"HH24:MI') end,
    'labTs', case when e.lab is null then null else e.lab at time zone e.tz end,
    'veladas', e.veladas, 'misiones', to_jsonb(e.misiones))
$$;

-- ---------- Invitados ----------
create or replace function public.get_event(p_slug text) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when e.slug is null then null else public.ev_json(e) || jsonb_build_object('now', now()) end
  from (select 1) x left join public.events e on e.slug = p_slug
$$;

-- Registro único por teléfono y evento: una vez hecho, no se puede cambiar.
create or replace function public.register_guest(p_slug text, p_guest text, p_name text, p_email text, p_lado text, p_mision text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e public.events; g public.guests;
begin
  select * into e from public.events where slug = p_slug;
  if not found then raise exception 'evento_inexistente'; end if;
  if now() not between public.ev_start(e) and public.ev_end(e) then raise exception 'fuera_de_horario'; end if;
  insert into public.guests(guest_id, evento, name, email, lado, mision)
  values (p_guest, p_slug, left(trim(p_name),40), lower(trim(p_email)), case when e.formato='boda' then p_lado end, left(p_mision,120))
  on conflict (evento, guest_id) do nothing;
  select * into g from public.guests where evento = p_slug and guest_id = p_guest;
  return jsonb_build_object('name', g.name, 'email', g.email, 'lado', g.lado, 'mision', g.mision);
end $$;

-- Registra una foto ya subida. Controla horario, límite de fotos y misión única.
create or replace function public.add_photo(p_slug text, p_guest text, p_id text, p_velada boolean, p_mision_foto boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e public.events; n int; ready timestamptz; path text := p_slug || '/' || p_guest || '/' || p_id || '.jpg';
begin
  select * into e from public.events where slug = p_slug for update;
  if not found then raise exception 'evento_inexistente'; end if;
  if now() not between public.ev_start(e) and public.ev_end(e) then raise exception 'fuera_de_horario'; end if;
  if not exists (select 1 from public.guests where evento = p_slug and guest_id = p_guest) then raise exception 'sin_registro'; end if;
  select count(*) into n from public.photos where evento = p_slug and guest_id = p_guest;
  if n >= e.max_fotos then raise exception 'rollo_terminado'; end if;
  if p_mision_foto and exists (select 1 from public.photos where evento = p_slug and guest_id = p_guest and mision_foto) then
    p_mision_foto := false;
  end if;
  ready := case when e.modo = 'junto' and e.lab is not null then e.lab at time zone e.tz
                else now() + make_interval(secs => e.horas * 3600) end;
  insert into public.photos(id, evento, guest_id, path, velada, mision_foto, ready_at)
  values (p_id, p_slug, p_guest, path, coalesce(p_velada,false), coalesce(p_mision_foto,false), ready);
  return jsonb_build_object('id', p_id, 'path', path, 'ready_at', ready, 'taken_at', now());
end $$;

-- Lista del evento. Lo que todavía está en el cuarto oscuro no muestra su archivo ni si salió velada.
create or replace function public.list_photos(p_slug text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'guest_id', p.guest_id, 'guest_name', g.name, 'lado', g.lado,
    'taken_at', p.taken_at, 'ready_at', p.ready_at,
    'ready', p.ready_at <= now(),
    'path',        case when p.ready_at <= now() then p.path end,
    'velada',      case when p.ready_at <= now() then p.velada end,
    'mision_foto', case when p.ready_at <= now() then p.mision_foto end,
    'mision',      case when p.ready_at <= now() and p.mision_foto then g.mision end
  ) order by p.taken_at), '[]'::jsonb)
  from public.photos p join public.guests g on g.evento = p.evento and g.guest_id = p.guest_id
  where p.evento = p_slug
$$;

-- ---------- Administrador (con clave) ----------
create or replace function public.is_admin(p_key text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from public.settings where key = 'admin_hash' and value = extensions.crypt(coalesce(p_key,''), value))
$$;

create or replace function public.admin_list(p_key text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  return coalesce((select jsonb_agg(public.ev_json(e) || jsonb_build_object(
      'fotos',     (select count(*) from public.photos p where p.evento = e.slug),
      'invitados', (select count(*) from public.guests g where g.evento = e.slug),
      'now', now()) order by e.fecha desc) from public.events e), '[]'::jsonb);
end $$;

create or replace function public.admin_create_event(p_key text, p_ev jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_slug text; base text;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  base := trim(both '-' from regexp_replace(lower(translate(p_ev->>'novios','áéíóúüñÁÉÍÓÚÜÑ&','aeiouunaeiouun ')), '[^a-z0-9]+', '-', 'g'));
  v_slug := left(base, 30) || '-' || to_char((p_ev->>'fecha')::date, 'YYMMDD') || '-' || substr(md5(random()::text), 1, 4);
  insert into public.events(slug, formato, nombre, fecha, hora_inicio, hora_fin, max_fotos, modo, horas, lab, veladas, misiones)
  values (v_slug, coalesce(p_ev->>'formato','boda'), p_ev->>'novios', (p_ev->>'fecha')::date,
          (p_ev->>'inicio')::time, (p_ev->>'fin')::time, coalesce((p_ev->>'maxFotos')::int, 5),
          coalesce(p_ev->>'modo','junto'), coalesce((p_ev->>'horas')::numeric, 3),
          coalesce(nullif(p_ev->>'lab','')::timestamp, ((p_ev->>'fecha')::date + 1) + time '12:00'), coalesce((p_ev->>'veladas')::boolean, true),
          coalesce(array(select jsonb_array_elements_text(p_ev->'misiones')), '{}'));
  return (select public.ev_json(e) from public.events e where e.slug = v_slug);
end $$;

create or replace function public.admin_delete_event(p_key text, p_slug text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  delete from public.events where slug = p_slug;   -- borra invitados y fotos del evento (los archivos quedan en Storage)
end $$;

revoke all on function public.ev_start(public.events), public.ev_end(public.events), public.ev_json(public.events) from public;
grant execute on function public.get_event(text), public.register_guest(text,text,text,text,text,text),
  public.add_photo(text,text,text,boolean,boolean), public.list_photos(text),
  public.admin_list(text), public.admin_create_event(text,jsonb), public.admin_delete_event(text,text)
  to anon, authenticated;
revoke execute on function public.is_admin(text) from anon, authenticated, public;

-- ---------- Storage: fotos privadas ----------
-- Chequeos que usan las reglas de Storage (corren con permisos propios para leer las tablas privadas)
create or replace function public.co_can_upload(p_name text) returns boolean
language sql stable security definer set search_path = public, storage as $$
  select exists (select 1 from public.events e
                 where e.slug = (storage.foldername(p_name))[1]
                   and now() between public.ev_start(e) and public.ev_end(e))
     and exists (select 1 from public.guests g
                 where g.evento = (storage.foldername(p_name))[1] and g.guest_id = (storage.foldername(p_name))[2])
     and (select count(*) from public.photos p
          where p.evento = (storage.foldername(p_name))[1] and p.guest_id = (storage.foldername(p_name))[2])
         < (select e.max_fotos from public.events e where e.slug = (storage.foldername(p_name))[1])
$$;
create or replace function public.co_can_view(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.photos p where p.path = p_name and p.ready_at <= now())
$$;
grant execute on function public.co_can_upload(text), public.co_can_view(text) to anon, authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('fotos', 'fotos', false, 8388608, array['image/jpeg'])
on conflict (id) do update set public = false, file_size_limit = 8388608, allowed_mime_types = array['image/jpeg'];

drop policy if exists "co_subir_fotos" on storage.objects;
drop policy if exists "co_ver_reveladas" on storage.objects;
-- Subir: sólo a la carpeta de un evento que está en horario, y sólo un invitado registrado.
create policy "co_subir_fotos" on storage.objects for insert to anon, authenticated
with check (bucket_id = 'fotos' and public.co_can_upload(name));
-- Ver: sólo fotos ya reveladas. Lo que está en el cuarto oscuro no se puede abrir de ninguna forma.
create policy "co_ver_reveladas" on storage.objects for select to anon, authenticated
using (bucket_id = 'fotos' and public.co_can_view(name));

-- ---------- Mails: uno por invitado cuando se revela su rollo ----------
create extension if not exists pg_net;
create extension if not exists pg_cron;

create or replace function public.send_mails() returns int
language plpgsql security definer set search_path = public as $$
declare r record; k text; site text; sender text; n int := 0; body text;
begin
  select value into k from public.settings where key = 'resend_key';
  select value into site from public.settings where key = 'site_url';
  select value into sender from public.settings where key = 'mail_from';
  if k is null or site is null or sender is null then return 0; end if;
  for r in
    select g.evento, g.guest_id, g.name, g.email, e.nombre, e.formato, count(p.*) as fotos, max(p.taken_at) as ultima
    from public.guests g
    join public.events e on e.slug = g.evento
    join public.photos p on p.evento = g.evento and p.guest_id = g.guest_id
    group by g.evento, g.guest_id, g.name, g.email, g.mailed_at, e.nombre, e.formato
    having max(p.ready_at) <= now() and (g.mailed_at is null or g.mailed_at < max(p.taken_at))
    limit 50
  loop
    body := format(
      '<div style="font-family:Georgia,serif;background:#2a0c16;color:#f8e6e2;padding:32px;border-radius:16px;max-width:520px">'
      || '<p style="font-family:monospace;color:#ff8a2a;letter-spacing:2px;margin:0">CUARTO OSCURO</p>'
      || '<h1 style="font-weight:400;font-size:30px;margin:12px 0">%s, tus fotos salieron del cuarto oscuro.</h1>'
      || '<p style="font-family:Arial,sans-serif;font-size:16px;line-height:1.5">Se revelaron tus %s %s de <b>%s</b>. Ahí están, junto a las de todos los invitados.</p>'
      || '<p><a href="%s/#album-%s" style="display:inline-block;background:#f8e6e2;color:#2a0c16;padding:14px 22px;border-radius:12px;text-decoration:none;font-family:Arial,sans-serif;font-weight:bold">Ver el álbum</a></p>'
      || '</div>',
      r.name, r.fotos, case when r.fotos = 1 then 'foto' else 'fotos' end, r.nombre, site, r.evento);
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
      body := jsonb_build_object('from', sender, 'to', jsonb_build_array(r.email),
                                 'subject', 'Tus fotos de ' || r.nombre || ' ya se revelaron', 'html', body));
    update public.guests set mailed_at = now() where evento = r.evento and guest_id = r.guest_id;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.send_mails() from anon, authenticated, public;

select cron.unschedule('cuarto-oscuro-mails') where exists (select 1 from cron.job where jobname = 'cuarto-oscuro-mails');
select cron.schedule('cuarto-oscuro-mails', '*/10 * * * *', 'select public.send_mails()');

alter table public.events add column if not exists portada_n int not null default (1 + floor(random()*4))::int;
alter table public.guests add column if not exists portada boolean not null default false;

create or replace function public.register_guest(p_slug text, p_guest text, p_name text, p_email text, p_lado text, p_mision text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e public.events; g public.guests; n int; es_portada boolean;
begin
  select * into e from public.events where slug = p_slug for update;
  if not found then raise exception 'evento_inexistente'; end if;
  if now() not between public.ev_start(e) and public.ev_end(e) then raise exception 'fuera_de_horario'; end if;
  if not exists (select 1 from public.guests where evento = p_slug and guest_id = p_guest) then
    select count(*) into n from public.guests where evento = p_slug;
    es_portada := (n + 1 >= e.portada_n) and not exists (select 1 from public.guests where evento = p_slug and portada);
    insert into public.guests(guest_id, evento, name, email, lado, mision, portada)
    values (p_guest, p_slug, left(trim(p_name),40), lower(trim(p_email)), case when e.formato='boda' then p_lado end,
            case when es_portada then 'La portada del álbum' else left(p_mision,120) end, es_portada);
  end if;
  select * into g from public.guests where evento = p_slug and guest_id = p_guest;
  return jsonb_build_object('name', g.name, 'email', g.email, 'lado', g.lado, 'mision', g.mision, 'portada', g.portada);
end $$;

create or replace function public.list_photos(p_slug text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'guest_id', p.guest_id, 'guest_name', g.name, 'lado', g.lado,
    'taken_at', p.taken_at, 'ready_at', p.ready_at,
    'ready', p.ready_at <= now(),
    'path',        case when p.ready_at <= now() then p.path end,
    'velada',      case when p.ready_at <= now() then p.velada end,
    'mision_foto', case when p.ready_at <= now() then p.mision_foto end,
    'mision',      case when p.ready_at <= now() and p.mision_foto then g.mision end,
    'portada',     case when p.ready_at <= now() then (p.mision_foto and g.portada) end
  ) order by p.taken_at), '[]'::jsonb)
  from public.photos p join public.guests g on g.evento = p.evento and g.guest_id = p.guest_id
  where p.evento = p_slug
$$;

create or replace function public.register_guest(p_slug text, p_guest text, p_name text, p_email text, p_lado text, p_mision text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e public.events; g public.guests; n int; es_portada boolean;
begin
  select * into e from public.events where slug = p_slug for update;
  if not found then raise exception 'evento_inexistente'; end if;
  if now() not between public.ev_start(e) and public.ev_end(e) then raise exception 'fuera_de_horario'; end if;
  -- el mail identifica al invitado en el evento: mismo mail desde otro navegador = mismo rollo
  select * into g from public.guests where evento = p_slug and email = lower(trim(p_email)) order by created_at limit 1;
  if not found then
    select * into g from public.guests where evento = p_slug and guest_id = p_guest;
  end if;
  if not found then
    select count(*) into n from public.guests where evento = p_slug;
    es_portada := (n + 1 >= e.portada_n) and not exists (select 1 from public.guests where evento = p_slug and portada);
    insert into public.guests(guest_id, evento, name, email, lado, mision, portada)
    values (p_guest, p_slug, left(trim(p_name),40), lower(trim(p_email)), case when e.formato='boda' then p_lado end,
            case when es_portada then 'La portada del álbum' else left(p_mision,120) end, es_portada)
    returning * into g;
  end if;
  return jsonb_build_object('guest_id', g.guest_id, 'name', g.name, 'email', g.email, 'lado', g.lado, 'mision', g.mision, 'portada', g.portada);
end $$;

create or replace function public.co_can_view(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.photos p where p.path = p_name and p.ready_at <= now())
      or (p_name like '%\_mini.jpg' and exists (select 1 from public.photos p where p.path = replace(p_name, '_mini.jpg', '.jpg')))
$$;

alter table public.events add column if not exists grupos jsonb not null default '[]'::jsonb;
alter table public.guests drop constraint if exists guests_lado_check;

create or replace function public.ev_json(e public.events) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'slug', e.slug, 'formato', e.formato, 'novios', e.nombre, 'fecha', e.fecha,
    'inicio', to_char(e.hora_inicio,'HH24:MI'), 'fin', to_char(e.hora_fin,'HH24:MI'),
    'start', public.ev_start(e), 'end', public.ev_end(e),
    'maxFotos', e.max_fotos, 'modo', e.modo, 'horas', e.horas,
    'lab', case when e.lab is null then null else to_char(e.lab,'YYYY-MM-DD"T"HH24:MI') end,
    'labTs', case when e.lab is null then null else e.lab at time zone e.tz end,
    'veladas', e.veladas, 'misiones', to_jsonb(e.misiones), 'grupos', e.grupos)
$$;

create or replace function public.admin_create_event(p_key text, p_ev jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_slug text; base text; v_grupos jsonb;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  base := trim(both '-' from regexp_replace(lower(translate(p_ev->>'novios','áéíóúüñÁÉÍÓÚÜÑ&','aeiouunaeiouun ')), '[^a-z0-9]+', '-', 'g'));
  v_slug := left(base, 30) || '-' || to_char((p_ev->>'fecha')::date, 'YYMMDD') || '-' || substr(md5(random()::text), 1, 4);
  v_grupos := case when coalesce(p_ev->>'formato','boda') = 'fiesta' and jsonb_typeof(p_ev->'grupos') = 'array' then p_ev->'grupos' else '[]'::jsonb end;
  insert into public.events(slug, formato, nombre, fecha, hora_inicio, hora_fin, max_fotos, modo, horas, lab, veladas, misiones, grupos)
  values (v_slug, coalesce(p_ev->>'formato','boda'), p_ev->>'novios', (p_ev->>'fecha')::date,
          (p_ev->>'inicio')::time, (p_ev->>'fin')::time, coalesce((p_ev->>'maxFotos')::int, 5),
          coalesce(p_ev->>'modo','junto'), coalesce((p_ev->>'horas')::numeric, 3),
          coalesce(nullif(p_ev->>'lab','')::timestamp, ((p_ev->>'fecha')::date + 1) + time '12:00'), coalesce((p_ev->>'veladas')::boolean, true),
          coalesce(array(select jsonb_array_elements_text(p_ev->'misiones')), '{}'), v_grupos);
  return (select public.ev_json(e) from public.events e where e.slug = v_slug);
end $$;

create or replace function public.register_guest(p_slug text, p_guest text, p_name text, p_email text, p_lado text, p_mision text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e public.events; g public.guests; n int; es_portada boolean; v_lado text;
begin
  select * into e from public.events where slug = p_slug for update;
  if not found then raise exception 'evento_inexistente'; end if;
  if now() not between public.ev_start(e) and public.ev_end(e) then raise exception 'fuera_de_horario'; end if;
  select * into g from public.guests where evento = p_slug and email = lower(trim(p_email)) order by created_at limit 1;
  if not found then
    select * into g from public.guests where evento = p_slug and guest_id = p_guest;
  end if;
  if not found then
    -- boda: familia a/b · fiesta: uno de los grupos del evento
    v_lado := case when e.formato = 'boda' and p_lado in ('a','b') then p_lado
                   when e.formato = 'fiesta' and exists (select 1 from jsonb_array_elements(e.grupos) x where x->>'id' = p_lado) then p_lado end;
    select count(*) into n from public.guests where evento = p_slug;
    es_portada := (n + 1 >= e.portada_n) and not exists (select 1 from public.guests where evento = p_slug and portada);
    insert into public.guests(guest_id, evento, name, email, lado, mision, portada)
    values (p_guest, p_slug, left(trim(p_name),40), lower(trim(p_email)), v_lado,
            case when es_portada then 'La portada del álbum' else left(p_mision,120) end, es_portada)
    returning * into g;
  end if;
  return jsonb_build_object('guest_id', g.guest_id, 'name', g.name, 'email', g.email, 'lado', g.lado, 'mision', g.mision, 'portada', g.portada);
end $$;

alter table public.events add column if not exists fecha_fin date;

create or replace function public.ev_end(e public.events) returns timestamptz
language sql stable as $$
  select case when e.fecha_fin is not null then (e.fecha_fin + e.hora_fin) at time zone e.tz
    else ((e.fecha + e.hora_fin) + case when e.hora_fin <= e.hora_inicio then interval '1 day' else interval '0' end) at time zone e.tz end
$$;

create or replace function public.ev_json(e public.events) returns jsonb
language sql stable as $$
  select jsonb_build_object(
    'slug', e.slug, 'formato', e.formato, 'novios', e.nombre, 'fecha', e.fecha,
    'fechaFin', coalesce(e.fecha_fin, (public.ev_end(e) at time zone e.tz)::date),
    'inicio', to_char(e.hora_inicio,'HH24:MI'), 'fin', to_char(e.hora_fin,'HH24:MI'),
    'start', public.ev_start(e), 'end', public.ev_end(e),
    'maxFotos', e.max_fotos, 'modo', e.modo, 'horas', e.horas,
    'lab', case when e.lab is null then null else to_char(e.lab,'YYYY-MM-DD"T"HH24:MI') end,
    'labTs', case when e.lab is null then null else e.lab at time zone e.tz end,
    'veladas', e.veladas, 'misiones', to_jsonb(e.misiones), 'grupos', e.grupos)
$$;

create or replace function public.admin_create_event(p_key text, p_ev jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_slug text; base text; v_grupos jsonb;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  base := trim(both '-' from regexp_replace(lower(translate(p_ev->>'novios','áéíóúüñÁÉÍÓÚÜÑ&','aeiouunaeiouun ')), '[^a-z0-9]+', '-', 'g'));
  v_slug := left(base, 30) || '-' || to_char((p_ev->>'fecha')::date, 'YYMMDD') || '-' || substr(md5(random()::text), 1, 4);
  v_grupos := case when coalesce(p_ev->>'formato','boda') = 'fiesta' and jsonb_typeof(p_ev->'grupos') = 'array' then p_ev->'grupos' else '[]'::jsonb end;
  insert into public.events(slug, formato, nombre, fecha, fecha_fin, hora_inicio, hora_fin, max_fotos, modo, horas, lab, veladas, misiones, grupos)
  values (v_slug, coalesce(p_ev->>'formato','boda'), p_ev->>'novios', (p_ev->>'fecha')::date, nullif(p_ev->>'fechaFin','')::date,
          (p_ev->>'inicio')::time, (p_ev->>'fin')::time, coalesce((p_ev->>'maxFotos')::int, 5),
          coalesce(p_ev->>'modo','junto'), coalesce((p_ev->>'horas')::numeric, 3),
          coalesce(nullif(p_ev->>'lab','')::timestamp, ((p_ev->>'fecha')::date + 1) + time '12:00'), coalesce((p_ev->>'veladas')::boolean, true),
          coalesce(array(select jsonb_array_elements_text(p_ev->'misiones')), '{}'), v_grupos);
  return (select public.ev_json(e) from public.events e where e.slug = v_slug);
end $$;

create or replace function public.admin_update_event(p_key text, p_slug text, p_ev jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.events;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  update public.events set
    formato     = coalesce(p_ev->>'formato', formato),
    nombre      = coalesce(nullif(trim(p_ev->>'novios'),''), nombre),
    fecha       = coalesce((p_ev->>'fecha')::date, fecha),
    fecha_fin   = coalesce(nullif(p_ev->>'fechaFin','')::date, fecha_fin),
    hora_inicio = coalesce((p_ev->>'inicio')::time, hora_inicio),
    hora_fin    = coalesce((p_ev->>'fin')::time, hora_fin),
    max_fotos   = coalesce((p_ev->>'maxFotos')::int, max_fotos),
    modo        = coalesce(p_ev->>'modo', modo),
    horas       = coalesce((p_ev->>'horas')::numeric, horas),
    lab         = coalesce(nullif(p_ev->>'lab','')::timestamp, lab),
    veladas     = coalesce((p_ev->>'veladas')::boolean, veladas),
    misiones    = case when p_ev ? 'misiones' then coalesce(array(select jsonb_array_elements_text(p_ev->'misiones')), '{}') else misiones end,
    grupos      = case when p_ev ? 'grupos' and coalesce(p_ev->>'formato', formato) = 'fiesta' then p_ev->'grupos'
                       when coalesce(p_ev->>'formato', formato) = 'boda' then '[]'::jsonb else grupos end
  where slug = p_slug
  returning * into e;
  if not found then raise exception 'evento_inexistente'; end if;
  -- las fotos ya sacadas toman la nueva hora de revelado
  update public.photos set ready_at = case when e.modo = 'junto' and e.lab is not null then e.lab at time zone e.tz
                                           else taken_at + make_interval(secs => e.horas * 3600) end
   where evento = p_slug;
  return public.ev_json(e);
end $$;
grant execute on function public.admin_update_event(text,text,jsonb) to anon, authenticated;

-- ===== Reglas de horarios + Revelar ahora =====
create or replace function public.co_check_times() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_lab timestamptz; labchg boolean; finchg boolean;
begin
  if current_setting('co.reveal', true) = '1' then return new; end if;
  if public.ev_end(new) <= public.ev_start(new) then raise exception 'fin_antes_inicio'; end if;
  if new.modo = 'junto' and new.lab is not null then
    v_lab := new.lab at time zone new.tz;
    labchg := tg_op = 'INSERT' or new.lab is distinct from old.lab or new.modo is distinct from old.modo;
    finchg := tg_op = 'INSERT' or public.ev_end(new) is distinct from public.ev_end(old);
    if labchg and v_lab < now() then raise exception 'revelado_pasado'; end if;
    if (labchg or finchg) and v_lab < public.ev_end(new) + interval '4 hours' then raise exception 'revelado_muy_pronto'; end if;
  end if;
  return new;
end $$;
drop trigger if exists co_check_times on public.events;
create trigger co_check_times before insert or update on public.events for each row execute function public.co_check_times();

create or replace function public.admin_reveal_now(p_key text, p_slug text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.events;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  perform set_config('co.reveal', '1', true);
  update public.events set modo = 'junto', lab = date_trunc('minute', now() at time zone tz)
   where slug = p_slug returning * into e;
  if not found then raise exception 'evento_inexistente'; end if;
  perform set_config('co.reveal', '', true);
  update public.photos set ready_at = now() where evento = p_slug and ready_at > now();
  return public.ev_json(e);
end $$;
grant execute on function public.admin_reveal_now(text,text) to anon, authenticated;
select count(*) as reglas_ok from pg_proc where proname in ('admin_reveal_now','co_check_times');

-- ===== Deshacer revelado =====
alter table public.events add column if not exists rev_prev jsonb;

create or replace function public.admin_list(p_key text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  return coalesce((select jsonb_agg(public.ev_json(e) || jsonb_build_object(
      'fotos',     (select count(*) from public.photos p where p.evento = e.slug),
      'invitados', (select count(*) from public.guests g where g.evento = e.slug),
      'revelado',  e.rev_prev is not null,
      'now', now()) order by e.fecha desc) from public.events e), '[]'::jsonb);
end $$;

create or replace function public.admin_reveal_now(p_key text, p_slug text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.events;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  perform set_config('co.reveal', '1', true);
  update public.events set
      rev_prev = coalesce(rev_prev, jsonb_build_object('modo', modo, 'lab', lab)),
      modo = 'junto', lab = date_trunc('minute', now() at time zone tz)
   where slug = p_slug returning * into e;
  if not found then raise exception 'evento_inexistente'; end if;
  perform set_config('co.reveal', '', true);
  update public.photos set ready_at = now() where evento = p_slug and ready_at > now();
  return public.ev_json(e);
end $$;

create or replace function public.admin_unreveal(p_key text, p_slug text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.events;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  perform set_config('co.reveal', '1', true);
  update public.events set
      modo = coalesce(rev_prev->>'modo', modo),
      lab = case when rev_prev ? 'lab' then (rev_prev->>'lab')::timestamp else lab end,
      rev_prev = null
   where slug = p_slug and rev_prev is not null returning * into e;
  if not found then raise exception 'sin_revelado'; end if;
  perform set_config('co.reveal', '', true);
  update public.photos set ready_at = case when e.modo = 'junto' and e.lab is not null then e.lab at time zone e.tz
                                           else taken_at + make_interval(secs => e.horas * 3600) end
   where evento = p_slug;
  return public.ev_json(e);
end $$;

create or replace function public.admin_update_event_clear_rev() returns trigger
language plpgsql as $$
begin
  if current_setting('co.reveal', true) is distinct from '1' and (new.lab is distinct from old.lab or new.modo is distinct from old.modo) then new.rev_prev := null; end if;
  return new;
end $$;
drop trigger if exists co_clear_rev on public.events;
create trigger co_clear_rev before update on public.events for each row execute function public.admin_update_event_clear_rev();

grant execute on function public.admin_unreveal(text,text) to anon, authenticated;
select count(*) as deshacer_ok from pg_proc where proname in ('admin_unreveal','admin_reveal_now');

-- ===== Mail manual tras Revelar ahora =====
alter table public.events add column if not exists mail_hold boolean not null default false;
drop function if exists public.send_mails();
create or replace function public.send_mails(p_slug text default null) returns int
language plpgsql security definer set search_path = public as $$
declare r record; k text; site text; sender text; n int := 0; body text;
begin
  select value into k from public.settings where key = 'resend_key';
  select value into site from public.settings where key = 'site_url';
  select value into sender from public.settings where key = 'mail_from';
  if k is null or site is null or sender is null then return 0; end if;
  for r in
    select g.evento, g.guest_id, g.name, g.email, e.nombre, e.formato, count(p.*) as fotos, max(p.taken_at) as ultima
    from public.guests g
    join public.events e on e.slug = g.evento
    join public.photos p on p.evento = g.evento and p.guest_id = g.guest_id
    where not e.mail_hold and (p_slug is null or g.evento = p_slug)
    group by g.evento, g.guest_id, g.name, g.email, g.mailed_at, e.nombre, e.formato
    having max(p.ready_at) <= now() and (g.mailed_at is null or g.mailed_at < max(p.taken_at))
    limit 50
  loop
    body := format(
      '<div style="font-family:Georgia,serif;background:#2a0c16;color:#f8e6e2;padding:32px;border-radius:16px;max-width:520px">'
      || '<p style="font-family:monospace;color:#ff8a2a;letter-spacing:2px;margin:0">CUARTO OSCURO</p>'
      || '<h1 style="font-weight:400;font-size:30px;margin:12px 0">%s, tus fotos salieron del cuarto oscuro.</h1>'
      || '<p style="font-family:Arial,sans-serif;font-size:16px;line-height:1.5">Se revelaron tus %s %s de <b>%s</b>. Ahí están, junto a las de todos los invitados.</p>'
      || '<p><a href="%s/#album-%s" style="display:inline-block;background:#f8e6e2;color:#2a0c16;padding:14px 22px;border-radius:12px;text-decoration:none;font-family:Arial,sans-serif;font-weight:bold">Ver el álbum</a></p>'
      || '</div>',
      r.name, r.fotos, case when r.fotos = 1 then 'foto' else 'fotos' end, r.nombre, site, r.evento);
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
      body := jsonb_build_object('from', sender, 'to', jsonb_build_array(r.email),
                                 'subject', 'Tus fotos de ' || r.nombre || ' ya se revelaron', 'html', body));
    update public.guests set mailed_at = now() where evento = r.evento and guest_id = r.guest_id;
    n := n + 1;
  end loop;
  return n;
end $$;

revoke execute on function public.send_mails(text) from anon, authenticated, public;

create or replace function public.admin_list(p_key text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  return coalesce((select jsonb_agg(public.ev_json(e) || jsonb_build_object(
      'fotos',     (select count(*) from public.photos p where p.evento = e.slug),
      'invitados', (select count(*) from public.guests g where g.evento = e.slug),
      'revelado',  e.rev_prev is not null,
      'mailHold',  e.mail_hold,
      'mailsOk',   (select count(*) = 3 from public.settings s where s.key in ('resend_key','site_url','mail_from')),
      'now', now()) order by e.fecha desc) from public.events e), '[]'::jsonb);
end $$;

create or replace function public.admin_reveal_now(p_key text, p_slug text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.events;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  perform set_config('co.reveal', '1', true);
  update public.events set
      rev_prev = coalesce(rev_prev, jsonb_build_object('modo', modo, 'lab', lab)),
      modo = 'junto', lab = date_trunc('minute', now() at time zone tz), mail_hold = true
   where slug = p_slug returning * into e;
  if not found then raise exception 'evento_inexistente'; end if;
  perform set_config('co.reveal', '', true);
  update public.photos set ready_at = now() where evento = p_slug and ready_at > now();
  return public.ev_json(e);
end $$;

create or replace function public.admin_unreveal(p_key text, p_slug text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.events;
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  perform set_config('co.reveal', '1', true);
  update public.events set
      modo = coalesce(rev_prev->>'modo', modo),
      lab = case when rev_prev ? 'lab' then (rev_prev->>'lab')::timestamp else lab end,
      rev_prev = null, mail_hold = false
   where slug = p_slug and rev_prev is not null returning * into e;
  if not found then raise exception 'sin_revelado'; end if;
  perform set_config('co.reveal', '', true);
  update public.photos set ready_at = case when e.modo = 'junto' and e.lab is not null then e.lab at time zone e.tz
                                           else taken_at + make_interval(secs => e.horas * 3600) end
   where evento = p_slug;
  return public.ev_json(e);
end $$;

create or replace function public.admin_update_event_clear_rev() returns trigger
language plpgsql as $$
begin
  if current_setting('co.reveal', true) is distinct from '1' and (new.lab is distinct from old.lab or new.modo is distinct from old.modo) then
    new.rev_prev := null; new.mail_hold := false;
  end if;
  return new;
end $$;

create or replace function public.admin_send_mails(p_key text, p_slug text) returns int
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  if (select count(*) from public.settings where key in ('resend_key','site_url','mail_from')) < 3 then raise exception 'mails_sin_configurar'; end if;
  update public.events set mail_hold = false where slug = p_slug;
  if not found then raise exception 'evento_inexistente'; end if;
  return public.send_mails(p_slug);
end $$;
grant execute on function public.admin_send_mails(text,text) to anon, authenticated;

select cron.unschedule('cuarto-oscuro-mails') where exists (select 1 from cron.job where jobname = 'cuarto-oscuro-mails');
select cron.schedule('cuarto-oscuro-mails', '*/10 * * * *', 'select public.send_mails()');
select count(*) as mails_ok from pg_proc where proname in ('admin_send_mails','send_mails');

-- ===== Mínimo de revelado configurable (Modo pruebas) =====
insert into public.settings(key, value) values ('min_lab_horas', '4') on conflict (key) do nothing;

create or replace function public.co_min_lab() returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((select value::numeric from public.settings where key = 'min_lab_horas'), 4)
$$;

create or replace function public.co_check_times() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_lab timestamptz; labchg boolean; finchg boolean;
begin
  if current_setting('co.reveal', true) = '1' then return new; end if;
  if public.ev_end(new) <= public.ev_start(new) then raise exception 'fin_antes_inicio'; end if;
  if new.modo = 'junto' and new.lab is not null then
    v_lab := new.lab at time zone new.tz;
    labchg := tg_op = 'INSERT' or new.lab is distinct from old.lab or new.modo is distinct from old.modo;
    finchg := tg_op = 'INSERT' or public.ev_end(new) is distinct from public.ev_end(old);
    if labchg and v_lab < now() then raise exception 'revelado_pasado'; end if;
    if (labchg or finchg) and v_lab < public.ev_end(new) + make_interval(secs => public.co_min_lab() * 3600) then raise exception 'revelado_muy_pronto'; end if;
  end if;
  return new;
end $$;

create or replace function public.admin_config(p_key text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  return jsonb_build_object('minLabH', public.co_min_lab());
end $$;

create or replace function public.admin_set_min_lab(p_key text, p_horas numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin(p_key) then raise exception 'clave_incorrecta'; end if;
  insert into public.settings(key, value) values ('min_lab_horas', greatest(0, least(48, p_horas))::text)
    on conflict (key) do update set value = excluded.value;
  return jsonb_build_object('minLabH', public.co_min_lab());
end $$;
grant execute on function public.admin_config(text), public.admin_set_min_lab(text,numeric) to anon, authenticated;
select count(*) as minlab_ok from pg_proc where proname in ('admin_config','admin_set_min_lab','co_min_lab');

-- ===== Marcar momento especial después de sacar la foto =====
create or replace function public.mark_special(p_slug text, p_guest text, p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare ph public.photos;
begin
  select * into ph from public.photos where id = p_id and evento = p_slug and guest_id = p_guest for update;
  if not found then raise exception 'foto_inexistente'; end if;
  if ph.ready_at <= now() then raise exception 'ya_revelada'; end if;
  if exists (select 1 from public.photos where evento = p_slug and guest_id = p_guest and mision_foto) then raise exception 'momento_ya_usado'; end if;
  if not exists (select 1 from public.guests where evento = p_slug and guest_id = p_guest and coalesce(mision,'') <> '') then raise exception 'sin_momento'; end if;
  update public.photos set mision_foto = true where id = p_id;
  return jsonb_build_object('ok', true, 'id', p_id);
end $$;
grant execute on function public.mark_special(text,text,text) to anon, authenticated;
select count(*) as marcar_ok from pg_proc where proname = 'mark_special';

-- ===== Formato viaje: fotos por día =====
alter table public.events drop constraint if exists events_formato_check;
alter table public.events add constraint events_formato_check check (formato in ('boda','fiesta','viaje'));

create or replace function public.add_photo(p_slug text, p_guest text, p_id text, p_velada boolean, p_mision_foto boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare e public.events; n int; ready timestamptz; path text := p_slug || '/' || p_guest || '/' || p_id || '.jpg';
begin
  select * into e from public.events where slug = p_slug for update;
  if not found then raise exception 'evento_inexistente'; end if;
  if now() not between public.ev_start(e) and public.ev_end(e) then raise exception 'fuera_de_horario'; end if;
  if not exists (select 1 from public.guests where evento = p_slug and guest_id = p_guest) then raise exception 'sin_registro'; end if;
  if e.formato = 'viaje' then
    select count(*) into n from public.photos where evento = p_slug and guest_id = p_guest
      and (taken_at at time zone e.tz)::date = (now() at time zone e.tz)::date;
    if n >= e.max_fotos then raise exception 'rollo_del_dia_terminado'; end if;
  else
    select count(*) into n from public.photos where evento = p_slug and guest_id = p_guest;
    if n >= e.max_fotos then raise exception 'rollo_terminado'; end if;
  end if;
  if p_mision_foto and exists (select 1 from public.photos where evento = p_slug and guest_id = p_guest and mision_foto) then
    p_mision_foto := false;
  end if;
  ready := case when e.modo = 'junto' and e.lab is not null then e.lab at time zone e.tz
                else now() + make_interval(secs => e.horas * 3600) end;
  insert into public.photos(id, evento, guest_id, path, velada, mision_foto, ready_at)
  values (p_id, p_slug, p_guest, path, coalesce(p_velada,false), coalesce(p_mision_foto,false), ready);
  return jsonb_build_object('id', p_id, 'path', path, 'ready_at', ready, 'taken_at', now());
end $$;
select count(*) as viaje_ok from pg_constraint where conname = 'events_formato_check' and pg_get_constraintdef(oid) like '%viaje%';
