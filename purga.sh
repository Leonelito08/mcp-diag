#!/usr/bin/env bash
# ============================================================================
# purga.sh — Borra los archivos viejos que la agencia ENVIÓ por Chatwoot
#
# Uso:  bash purga.sh ver            # solo lectura: qué borraría y cuánto libera
#       bash purga.sh aplicar 20     # borra los 20 más viejos (prueba)
#       bash purga.sh aplicar        # borra todos los que correspondan
#
# Qué borra:  PDFs y documentos, videos e imágenes ENVIADOS hace más de DIAS
#             días, en las cuentas de CUENTAS.
# Qué NO toca:
#   - los mensajes: el texto queda, con una marca que dice qué archivo había;
#   - lo que mandó el cliente (comprobantes, documentos, fotos);
#   - los audios;
#   - las conversaciones con la etiqueta ETIQUETA;
#   - un archivo que todavía usa otro mensaje más nuevo (dedup.sh los comparte):
#     se quita del mensaje viejo, pero queda en el disco.
#
# Cómo:
#   1. Todo lo de la base va en UNA transacción: si un control falla, no cambia
#      nada. Es SQL directo a propósito: no dispara webhooks ni automations.
#   2. Los archivos se borran del disco recién después del COMMIT, y solo si la
#      base ya no los conoce. Si se corta en el medio, la próxima corrida los
#      termina.
#   3. Cada corrida deja un registro de lo que borró en /root/purga/.
#
# Es IRREVERSIBLE para los archivos: el backup de la base no los trae de vuelta.
# ============================================================================
set -euo pipefail

DIAS="${DIAS:-90}"
CUENTAS="${CUENTAS:-3}"            # ids de cuenta de Chatwoot separados por coma
ETIQUETA="${ETIQUETA:-no_borrar}"

DB="chatwoot_production"
PG_FILTER="pgvector_pgvector"
VOL="${VOL:-/var/lib/docker/volumes/chatwoot_v410_chatwoot_storage/_data}"
DIR="${DIR:-/root/purga}"
AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODE="${1:-}"
LIMITE="${2:-}"

uso() { echo "Uso: bash purga.sh {ver|aplicar [cantidad]}"; exit 1; }

[[ "$MODE" == "ver" || "$MODE" == "aplicar" ]] || uso
[[ "$DIAS" =~ ^[0-9]+$ ]] || { echo "ERROR: DIAS inválido"; exit 1; }
[ "$DIAS" -ge 30 ] || { echo "ERROR: DIAS=$DIAS. No borro nada de menos de 30 días."; exit 1; }
[[ "$CUENTAS" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo "ERROR: CUENTAS inválido"; exit 1; }
[[ "$ETIQUETA" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "ERROR: ETIQUETA inválida"; exit 1; }
[[ -z "$LIMITE" || "$LIMITE" =~ ^[1-9][0-9]*$ ]] || uso
[ -d "$VOL" ] || { echo "ERROR: no existe el volumen de adjuntos ($VOL)"; exit 1; }

CID=$(docker ps -q -f "name=${PG_FILTER}")
[ -n "$CID" ] || { echo "ERROR: no encuentro el container de Postgres (${PG_FILTER})"; exit 1; }

psql_db() { docker exec -i "$CID" psql -U postgres -d "$DB" -v ON_ERROR_STOP=1 -P pager=off "$@"; }

# Borra del disco los archivos de las listas pendientes. Vuelve a preguntarle a
# la base: una clave que la base todavía conoce no se borra nunca.
borrar_archivos() {
  local lista vivas libres borrados=0 ausentes=0 salteados=0 k p
  for lista in "$DIR"/archivos_*.txt; do
    [ -f "$lista" ] || continue
    vivas=$(mktemp)
    psql_db -At -c "SELECT key FROM active_storage_blobs" < /dev/null > "$vivas"
    [ -s "$vivas" ] || { echo "ERROR: la base no devolvió ningún archivo vivo; no borro nada."; rm -f "$vivas"; return 1; }
    libres=$(mktemp)
    # Las que están en la lista y la base ya no conoce.
    LC_ALL=C comm -23 <(LC_ALL=C sort -u "$lista") <(LC_ALL=C sort -u "$vivas") > "$libres"
    salteados=$((salteados + $(LC_ALL=C sort -u "$lista" | wc -l) - $(wc -l < "$libres")))
    while read -r k; do
      [[ "$k" =~ ^[A-Za-z0-9]{8,}$ ]] || continue
      p="$VOL/${k:0:2}/${k:2:2}/$k"
      if [ -f "$p" ]; then rm -f -- "$p"; borrados=$((borrados+1)); else ausentes=$((ausentes+1)); fi
    done < "$libres"
    rm -f "$libres"
    rm -f "$vivas"
    mv "$lista" "$lista.hecho"
  done
  echo "Archivos borrados del disco: $borrados | Ya no estaban: $ausentes | Salteados por seguridad: $salteados"
}

APLICAR=0
if [ "$MODE" = "aplicar" ]; then
  APLICAR=1
  mkdir -p "$DIR"; chmod 700 "$DIR"
  exec 9> "$DIR/.lock"
  flock -n 9 || { echo "ERROR: ya hay una purga corriendo."; exit 1; }
  # Si una corrida anterior se cortó entre la base y el disco, retoma su lista.
  if docker exec "$CID" test -f /tmp/purga_archivos.txt; then
    docker cp "$CID":/tmp/purga_archivos.txt "$DIR/archivos_retomado_$(date +%s).txt" > /dev/null
    docker exec "$CID" rm -f /tmp/purga_archivos.txt
  fi
  # Sin un backup de la base de las últimas 24 h, lo hace ahora.
  if [ -z "$(find /root -maxdepth 1 -name 'chatwoot_backup_*.dump' -size +1M -mmin -1440 2>/dev/null | head -1)" ]; then
    bash "$AQUI/dedup.sh" backup
  fi
fi

if [ -n "$LIMITE" ]; then LIM="LIMIT $LIMITE"; else LIM=""; fi

psql_db -v dias="$DIAS" -v cuentas="$CUENTAS" -v etiqueta="$ETIQUETA" -v limite="$LIM" -v aplicar="$APLICAR" <<'SQL'
\set QUIET on
BEGIN;
SET LOCAL lock_timeout = '10s';

-- created_at de Chatwoot es UTC sin zona.
CREATE TEMP TABLE corte ON COMMIT DROP AS
SELECT (now() AT TIME ZONE 'UTC') - make_interval(days => :dias) AS antes_de;

-- message_type: 0 recibido, 1 enviado, 2 actividad, 3 plantilla.
-- file_type: 0 imagen, 1 audio, 2 video, 3 archivo.
CREATE TEMP TABLE candidatos ON COMMIT DROP AS
SELECT a.id AS attachment_id, a.file_type, m.id AS message_id, m.created_at,
       c.id AS conversation_id, c.display_id, a.account_id,
       (:'etiqueta' = ANY (string_to_array(replace(COALESCE(c.cached_label_list, ''), ' ', ''), ','))
        OR EXISTS (SELECT 1 FROM taggings g JOIN tags t ON t.id = g.tag_id
                   WHERE g.taggable_type = 'Conversation' AND g.taggable_id = c.id AND t.name = :'etiqueta')) AS protegido
FROM attachments a
JOIN messages m ON m.id = a.message_id
JOIN conversations c ON c.id = m.conversation_id
WHERE a.account_id IN (:cuentas)
  AND m.message_type IN (1, 3)
  AND a.file_type IN (0, 2, 3)
  AND m.created_at < (SELECT antes_de FROM corte)
  AND EXISTS (SELECT 1 FROM active_storage_attachments s
              WHERE s.record_type = 'Attachment' AND s.record_id = a.id AND s.name = 'file');

CREATE TEMP TABLE viejos ON COMMIT DROP AS
SELECT * FROM candidatos WHERE NOT protegido
ORDER BY created_at, attachment_id
:limite;
CREATE UNIQUE INDEX ON viejos (attachment_id);
ANALYZE viejos;

CREATE TEMP TABLE vinculos ON COMMIT DROP AS
SELECT s.id, s.blob_id, v.attachment_id, v.message_id
FROM active_storage_attachments s JOIN viejos v ON v.attachment_id = s.record_id
WHERE s.record_type = 'Attachment' AND s.name = 'file';
CREATE UNIQUE INDEX ON vinculos (id);
CREATE INDEX ON vinculos (blob_id);
ANALYZE vinculos;

-- Se borra del disco solo lo que ya no usa nadie más.
CREATE TEMP TABLE blobs_libres ON COMMIT DROP AS
SELECT b.id, b.key, b.byte_size FROM active_storage_blobs b
WHERE b.id IN (SELECT blob_id FROM vinculos)
  AND NOT EXISTS (SELECT 1 FROM active_storage_attachments x
                  WHERE x.blob_id = b.id AND x.id NOT IN (SELECT id FROM vinculos))
  AND NOT EXISTS (SELECT 1 FROM active_storage_attachments x
                  WHERE x.record_type = 'ActiveStorage::Blob' AND x.record_id = b.id);

-- Las miniaturas de esas imágenes.
CREATE TEMP TABLE variantes ON COMMIT DROP AS
SELECT id FROM active_storage_variant_records WHERE blob_id IN (SELECT id FROM blobs_libres);
CREATE TEMP TABLE vinculos_mini ON COMMIT DROP AS
SELECT id, blob_id FROM active_storage_attachments
WHERE record_type = 'ActiveStorage::VariantRecord' AND record_id IN (SELECT id FROM variantes);
INSERT INTO blobs_libres
SELECT b.id, b.key, b.byte_size FROM active_storage_blobs b
WHERE b.id IN (SELECT blob_id FROM vinculos_mini)
  AND b.id NOT IN (SELECT id FROM blobs_libres)
  AND NOT EXISTS (SELECT 1 FROM active_storage_attachments x
                  WHERE x.blob_id = b.id
                    AND x.id NOT IN (SELECT id FROM vinculos_mini)
                    AND x.id NOT IN (SELECT id FROM vinculos))
  AND NOT EXISTS (SELECT 1 FROM active_storage_variant_records r WHERE r.blob_id = b.id);

CREATE TEMP TABLE registro ON COMMIT DROP AS
SELECT v.account_id AS cuenta, v.display_id AS conversacion, v.message_id AS mensaje,
       v.created_at::date AS enviado,
       CASE v.file_type WHEN 0 THEN 'imagen' WHEN 2 THEN 'video' ELSE 'archivo' END AS tipo,
       b.filename AS archivo, b.byte_size AS bytes,
       EXISTS (SELECT 1 FROM blobs_libres l WHERE l.id = b.id) AS borrado_del_disco
FROM viejos v
JOIN vinculos k ON k.attachment_id = v.attachment_id
JOIN active_storage_blobs b ON b.id = k.blob_id;

\echo
\echo == ENVIADOS ANTES DE ==
SELECT to_char(antes_de, 'DD/MM/YYYY') AS fecha FROM corte;

\echo == QUE SE BORRA ==
SELECT COALESCE(tipo, 'TOTAL') AS tipo, count(*) AS en_mensajes,
       count(DISTINCT (cuenta, conversacion)) AS chats
FROM registro GROUP BY ROLLUP (tipo) ORDER BY (tipo IS NULL), 2 DESC;

\echo == CUANTO LIBERA ==
SELECT count(*) AS archivos_en_disco, pg_size_pretty(COALESCE(sum(byte_size), 0)::bigint) AS libera FROM blobs_libres;

\echo == QUE QUEDA AFUERA ==
SELECT (SELECT count(*) FROM candidatos WHERE protegido) AS con_etiqueta,
       (SELECT count(DISTINCT conversation_id) FROM candidatos WHERE protegido) AS chats_con_etiqueta,
       (SELECT count(DISTINCT blob_id) FROM vinculos WHERE blob_id NOT IN (SELECT id FROM blobs_libres)) AS en_uso_por_mensajes_nuevos;

\echo == LOS 8 MAS PESADOS ==
SELECT enviado, conversacion, left(archivo, 60) AS archivo, pg_size_pretty(bytes) AS pesa
FROM registro WHERE borrado_del_disco ORDER BY bytes DESC, mensaje LIMIT 8;

\if :aplicar
CREATE TEMP TABLE antes ON COMMIT DROP AS
SELECT (SELECT count(*) FROM messages) AS mensajes,
       (SELECT count(*) FROM attachments) AS adjuntos,
       (SELECT count(*) FROM attachments a JOIN messages m ON m.id = a.message_id WHERE m.message_type = 0) AS recibidos,
       (SELECT count(*) FROM attachments WHERE file_type = 1) AS audios;

\echo == BORRANDO EN LA BASE ==
UPDATE messages m
SET content = CASE WHEN COALESCE(btrim(m.content), '') = '' THEN t.marca ELSE m.content || E'\n\n' || t.marca END,
    processed_message_content = CASE WHEN COALESCE(btrim(m.processed_message_content), '') = '' THEN t.marca ELSE m.processed_message_content || E'\n\n' || t.marca END
FROM (SELECT k.message_id,
             '[Archivo borrado por tener más de ' || :'dias' || ' días: ' || string_agg(b.filename, ', ' ORDER BY k.attachment_id) || ']' AS marca
      FROM vinculos k JOIN active_storage_blobs b ON b.id = k.blob_id GROUP BY k.message_id) t
WHERE m.id = t.message_id;

DELETE FROM active_storage_attachments WHERE id IN (SELECT id FROM vinculos);
DELETE FROM active_storage_attachments WHERE id IN (SELECT id FROM vinculos_mini);
DELETE FROM active_storage_variant_records WHERE id IN (SELECT id FROM variantes);
DELETE FROM active_storage_blobs WHERE id IN (SELECT id FROM blobs_libres);
DELETE FROM attachments WHERE id IN (SELECT attachment_id FROM viejos);

DO $$
DECLARE a record;
BEGIN
  SELECT * INTO a FROM antes;
  IF (SELECT count(*) FROM messages) < a.mensajes THEN
    RAISE EXCEPTION 'ABORTADO: faltan mensajes';
  END IF;
  IF (SELECT count(*) FROM attachments x JOIN messages m ON m.id = x.message_id WHERE m.message_type = 0) < a.recibidos THEN
    RAISE EXCEPTION 'ABORTADO: se borró algo que mandó un cliente';
  END IF;
  IF (SELECT count(*) FROM attachments WHERE file_type = 1) < a.audios THEN
    RAISE EXCEPTION 'ABORTADO: se borró un audio';
  END IF;
  IF a.adjuntos - (SELECT count(*) FROM attachments) > (SELECT count(*) FROM viejos) THEN
    RAISE EXCEPTION 'ABORTADO: se borraron más adjuntos que los elegidos';
  END IF;
  IF EXISTS (SELECT 1 FROM viejos WHERE created_at >= (SELECT antes_de FROM corte) OR protegido) THEN
    RAISE EXCEPTION 'ABORTADO: hay un archivo nuevo o protegido entre los elegidos';
  END IF;
  IF EXISTS (SELECT 1 FROM active_storage_attachments s LEFT JOIN active_storage_blobs b ON b.id = s.blob_id WHERE b.id IS NULL) THEN
    RAISE EXCEPTION 'ABORTADO: quedaría un adjunto sin archivo';
  END IF;
END $$;

\copy (SELECT key FROM blobs_libres) TO '/tmp/purga_archivos.txt'
\copy (SELECT * FROM registro ORDER BY enviado, mensaje) TO '/tmp/purga_registro.csv' WITH (FORMAT csv, HEADER)
COMMIT;
\echo OK: base actualizada.
\else
ROLLBACK;
\echo SOLO LECTURA: no se borro nada.
\endif
SQL

if [ "$MODE" = "ver" ]; then df -h / | tail -1; exit 0; fi

SELLO=$(date +%F_%H%M%S)
docker cp "$CID":/tmp/purga_registro.csv "$DIR/registro_$SELLO.csv" > /dev/null
docker cp "$CID":/tmp/purga_archivos.txt "$DIR/archivos_$SELLO.txt" > /dev/null
docker exec "$CID" rm -f /tmp/purga_archivos.txt /tmp/purga_registro.csv
echo "Disco ANTES:";   df -h / | tail -1
borrar_archivos
echo "Disco DESPUÉS:"; df -h / | tail -1
echo "Registro: $DIR/registro_$SELLO.csv"
