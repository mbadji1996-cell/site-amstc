#!/bin/bash
# ============================================================
# AMSTC - Veille des services, et relance de ce qui est tombe
#
#     bash veille-services.sh          (pose en cron, voir plus bas)
#
# POURQUOI CE SCRIPT EXISTE. Le 22 novembre 2026, supabase-storage
# s'est arrete. Personne ne l'a su pendant trente-quatre jours : les
# photos de l'annuaire, les 7 416 images de la mediatheque, les 358
# couvertures et les 64 documents reserves ont disparu en silence,
# parce que l'API, elle, repondait toujours. On ne l'a decouvert qu'en
# regardant une page.
#
# Deux lecons, toutes deux inscrites ici :
#
#   1. unless-stopped NE RELANCE PAS un conteneur arrete a la main.
#      Les trois services etaient en etat "stopped" : Docker considere
#      que c'est voulu et n'y touche plus. Il faut quelqu'un pour les
#      rallumer. C'est le role de ce script.
#
#   2. UN CODE HTTP NE PROUVE RIEN. Le controle de l'epoque demandait
#      un 400 sur une requete vide ; il passait meme sans MinIO, parce
#      que c'est Kong qui repondait. Ici on TELECHARGE un vrai fichier
#      et on verifie qu'il pese quelque chose. C'est la seule preuve
#      qui vaille.
#
# Le script ne touche qu'aux services declares ci-dessous. Studio et
# postgres-meta sont volontairement absents : ils sont eteints pour
# tenir dans 2 Go, rien de visible n'en depend, et on les rallume a la
# demande.
# ============================================================

set -uo pipefail

AMSTC="${AMSTC_PILE_AMSTC:-rffqs8ck1ckdixkuu2xjo5sc}"
CONSULT="${AMSTC_PILE_CONSULT:-qmy744bqv0xnafmr9nndu34t}"
BASE="${AMSTC_API:-https://api.amstc.org}"
SERVICES_AMSTC="${AMSTC_SERVICES_AMSTC:-supabase-db supabase-kong supabase-rest supabase-auth supabase-storage supabase-minio supabase-edge-functions}"
SERVICES_CONSULT="${AMSTC_SERVICES_CONSULT:-supabase-db supabase-kong supabase-rest supabase-auth}"

PROBLEME=0
dire() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ---------- 1. Les conteneurs declares tournent-ils ? ----------
releve() {
  local pile="$1" liste="$2" nom="$3" svc etat avant
  for svc in $liste; do
    etat=$(docker inspect -f '{{.State.Status}}' "$svc-$pile" 2>/dev/null || echo absent)
    avant="$etat"
    if [ "$etat" = running ]; then
      continue
    fi
    if [ "$etat" = absent ]; then
      dire "  $nom/$svc : CONTENEUR ABSENT - intervention manuelle"
      PROBLEME=1
      continue
    fi
    dire "  $nom/$svc : $etat, relance ..."
    if (cd "/data/coolify/services/$pile" && docker compose up -d --no-deps "$svc" >/dev/null 2>&1); then
      sleep 12
      etat=$(docker inspect -f '{{.State.Status}}' "$svc-$pile" 2>/dev/null || echo absent)
      if [ "$etat" = running ]; then
        dire "  $nom/$svc : RELANCE (etait $avant)"
      else
        dire "  $nom/$svc : LA RELANCE A ECHOUE (etat $etat)"
        PROBLEME=1
      fi
    else
      dire "  $nom/$svc : LA RELANCE A ECHOUE (docker compose)"
      PROBLEME=1
    fi
  done
}

dire "=== Conteneurs ==="
releve "$AMSTC" "$SERVICES_AMSTC" AMSTC
releve "$CONSULT" "$SERVICES_CONSULT" consultations

# ---------- 2. Le stockage rend-il vraiment un fichier ? ----------
# On ne code en dur aucun chemin : une photo de membre peut etre
# remplacee, une couverture supprimee. On demande a la base un objet
# qui existe maintenant, dans un panier public, et on le telecharge
# par l'adresse publique - donc a travers Traefik, Kong, storage-api
# et MinIO, la chaine entiere, comme un navigateur le ferait.
dire "=== Stockage (telechargement reel) ==="
OBJET=$(docker exec -i "supabase-db-$AMSTC" psql -U supabase_admin -d postgres -tA -c \
  "select o.bucket_id || '/' || o.name
     from storage.objects o
     join storage.buckets b on b.id = o.bucket_id
    where b.public and o.name is not null
    order by random() limit 1;" 2>/dev/null | tr -d '\r')

if [ -z "$OBJET" ]; then
  dire "  AUCUN OBJET PUBLIC TROUVE - la base ne repond pas, ou les paniers sont vides"
  PROBLEME=1
else
  LU=$(curl -s -m 45 -o /tmp/veille-objet -w '%{http_code} %{size_download}' \
       "$BASE/storage/v1/object/public/$OBJET" 2>/dev/null)
  CODE=${LU%% *}; TAILLE=${LU##* }
  if [ "$CODE" = 200 ] && [ "${TAILLE:-0}" -gt 100 ]; then
    dire "  OK : ${OBJET%%/*} rend $TAILLE octets"
  else
    dire "  STOCKAGE MUET : $OBJET -> code $CODE, $TAILLE octets"
    PROBLEME=1
  fi
  rm -f /tmp/veille-objet
fi

# ---------- 3. Les deux API repondent-elles ? ----------
dire "=== API ==="
for h in api.amstc.org api.consultations-amstc.org; do
  c=$(curl -s -m 30 -o /dev/null -w '%{http_code}' "https://$h/rest/v1/" \
      -H "apikey: ${AMSTC_ANON:-}" 2>/dev/null)
  case "$c" in
    200|401) dire "  $h : repond ($c)" ;;
    *)       dire "  $h : NE REPOND PAS ($c)"; PROBLEME=1 ;;
  esac
done

# ---------- 4. Reste-t-il de la memoire ? ----------
# 2 Go, deux piles Supabase et Coolify : c'est le plafond qui a tue
# storage en novembre. On le dit avant que ca recommence.
LIBRE=$(free -m | awk '/Mem:/{print $7}')
dire "=== Memoire : $LIBRE Mo disponibles ==="
if [ "${LIBRE:-0}" -lt 180 ]; then
  dire "  MARGE TROP FAIBLE - le noyau va bientot tuer un service"
  PROBLEME=1
fi

if [ "$PROBLEME" -eq 0 ]; then
  dire "=== Tout va bien ==="
else
  dire "=== DES PROBLEMES SUBSISTENT (voir plus haut) ==="
fi
exit $PROBLEME

# ============================================================
# POSE DU CRON (toutes les six heures, journal conserve) :
#
#   0 */6 * * * /bin/bash /root/veille-services.sh >> /var/log/veille-services.log 2>&1
#
# LECTURE DU JOURNAL :
#
#   tail -40 /var/log/veille-services.log
#   grep -E 'RELANCE|MUET|ECHOUE|ABSENT|FAIBLE' /var/log/veille-services.log
# ============================================================
