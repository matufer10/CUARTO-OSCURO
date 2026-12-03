-- =====================================================================
-- CUARTO OSCURO · ajustes privados
-- Completá los 4 valores entre comillas y corré esto en Supabase → SQL Editor.
-- Se puede volver a correr para cambiar cualquier valor (por ejemplo, la clave).
-- =====================================================================
insert into public.settings(key, value) values
  ('admin_hash', extensions.crypt('ACÁ_TU_CLAVE_DE_ADMIN', extensions.gen_salt('bf'))),  -- la clave para entrar al panel
  ('site_url',   'https://cuarto-oscuro.netlify.app'),                                  -- la dirección de tu web, sin / al final
  ('resend_key', 're_ACÁ_TU_API_KEY_DE_RESEND'),                                         -- Resend → API Keys
  ('mail_from',  'Cuarto Oscuro <fotos@tudominio.com>')                                  -- un mail de un dominio verificado en Resend
on conflict (key) do update set value = excluded.value;
