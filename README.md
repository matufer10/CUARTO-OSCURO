# Cuarto Oscuro

Cámara descartable digital para eventos: cada invitado escanea un QR, saca sus fotos a ciegas y se revelan horas después en el álbum del evento.

## Cómo está armado
- `index.html`: toda la web (invitados, panel de administrador y álbum). Se publica con GitHub Pages.
- `supabase/schema.sql`: base de datos, reglas y mails. Se pega en Supabase → SQL Editor → Run.
- `supabase/ajustes.sql`: clave de administrador, dirección del sitio y Resend.

## Direcciones
- Panel: `https://matufer10.github.io/CUARTO-OSCURO/#admin`
- Evento (lo que abre el QR): `.../#<evento>`
- Álbum de los novios / del evento: `.../#album-<evento>`

## Reglas que controla el servidor
- El QR sólo funciona en el horario del evento.
- Cada teléfono es un invitado, con su límite de fotos.
- Una foto no se puede ver hasta que se revela.
- La misión se marca una sola vez.
- Un mail por invitado cuando se revela su rollo (cada 10 minutos se revisa).
