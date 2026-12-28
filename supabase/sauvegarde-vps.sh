#!/bin/bash
# ============================================================
# AMSTC - Sauvegarde quotidienne du VPS
#
# Sauvegarde TOUTES les bases Postgres du serveur, pas seulement celles
# de l'AMSTC :
#   - supabase-db-*   les deux instances Supabase (amstc, consultations)
#   - db-*            les bases des autres applications déployées par
#                     Coolify (sontencare.com et suivantes)
#   - coolify-db      la configuration de Coolify elle-même - elle
#                     contient les VARIABLES D'ENVIRONNEMENT de tous les
#                     services, qui n'existent nulle part ailleurs : sans
#                     elle, il faudrait tout reconfigurer à la main.
#
# Plus les fichiers du Storage Supabase (photos des membres, pièces
# jointes).
#
# Les conteneurs sont DÉCOUVERTS automatiquement : aucun identifiant
# n'est écrit en dur, la sauvegarde continue donc de fonctionner si
# Coolify recrée un service avec un nouvel identifiant, et une nouvelle
# application déployée est prise en compte sans rien modifier ici.
#
# Installation : voir README-sauvegardes.md
# Vérification à blanc : bash sauvegarde-vps.sh --test
# ============================================================

set -uo pipefail

DEST="${AMSTC_BACKUP_DIR:-/var/backups/amstc}"
RETENTION_JOURS="${AMSTC_BACKUP_RETENTION:-14}"

# Quatre rétentions, parce que deux lieux et deux poids.
#
# Une nuit de dumps pèse 58 Mo, une nuit d'archives de fichiers 2 Go.
# Garder quatorze jours des deux EN LOCAL, c'était 28 Go de disque pour
# quinze copies quasi identiques des mêmes 13 000 photos.
#
# Le local ne sert qu'à réparer une bêtise de la veille ; c'est le
# distant qui tient la profondeur, et il ne coûte pas le disque du VPS.
# D'où des archives de fichiers gardées trois jours ici et quatorze
# là-bas, et des dumps - minuscules - poussés à soixante jours sur le
# distant : c'est la donnée qu'on voudra vraiment pouvoir remonter loin.
#
# Ceci ne tient QUE parce que l'envoi ne se fait plus avec
# « rsync --delete ». Si vous le remettez, le distant redeviendra le
# reflet du local et ces trois jours deviendront trois jours partout.
RETENTION_FICHIERS="${AMSTC_BACKUP_RETENTION_FICHIERS:-3}"
RETENTION_DISTANT_FICHIERS="${AMSTC_BACKUP_RETENTION_DISTANT_FICHIERS:-14}"
RETENTION_DISTANT_DUMPS="${AMSTC_BACKUP_RETENTION_DISTANT_DUMPS:-60}"

# Destination distante (rsync). Vide = sauvegarde locale seulement.
# Exemple Hetzner Storage Box : u123456@u123456.your-storagebox.de:amstc/
DISTANT="${AMSTC_BACKUP_REMOTE:-}"

DATE=$(date +%Y-%m-%d_%H%M)
JOURNAL="${DEST}/sauvegarde.log"
MODE_TEST=0
[ "${1:-}" = "--test" ] && MODE_TEST=1

dire() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ---------- Un seul exemplaire à la fois ----------
# Le nom des archives ne porte que la date à la minute près : deux
# exécutions simultanées écriraient DANS LES MÊMES FICHIERS, et les deux
# archives seraient corrompues. Le cas est arrivé - une tâche cron
# installée deux fois - et rien ne l'aurait signalé : les fichiers
# existaient, avec la bonne taille apparente.
#
# Le mode test n'est pas concerné : il n'écrit rien.
#
# L'ABSENCE DE flock NE DOIT PAS EMPÊCHER LA SAUVEGARDE. Sans le test
# « command -v », un système dépourvu de flock voyait la commande échouer,
# donc le verrou paraître déjà pris, et le script renoncer chaque nuit
# sans rien sauvegarder - en annonçant tranquillement qu'une sauvegarde
# était en cours. Perdre la protection contre les doublons est infiniment
# moins grave que perdre la sauvegarde elle-même.
if [ "$MODE_TEST" -eq 0 ] && command -v flock >/dev/null 2>&1; then
  exec 9>/var/lock/sauvegarde-amstc.lock
  if ! flock -n 9; then
    dire "Une sauvegarde est déjà en cours : celle-ci s'arrête."
    exit 0
  fi
fi

# Toute la sortie part aussi dans le journal (sauf en mode test, où on
# veut simplement lire le résultat à l'écran).
if [ "$MODE_TEST" -eq 0 ]; then
  mkdir -p "$DEST"
  exec > >(tee -a "$JOURNAL") 2>&1
fi

dire "=== Sauvegarde AMSTC ($([ "$MODE_TEST" -eq 1 ] && echo 'MODE TEST' || echo 'réelle')) ==="

CONTENEURS_DB=$(docker ps --format '{{.Names}}' \
  | grep -E '^(supabase-db-|db-|coolify-db$)' || true)
# Les fichiers du Storage se cherchent SUR LE DISQUE, pas dans docker ps.
#
# Pendant trente-quatre jours cette ligne a été :
#     docker ps --format '{{.Names}}' | grep '^supabase-storage-'
# `docker ps` ne liste que ce qui TOURNE. supabase-storage était arrêté
# depuis le 22 novembre, la liste revenait vide, la boucle d'archivage ne
# s'exécutait jamais, et le script écrivait « Sauvegarde terminée sans
# erreur ». Les 13 227 fichiers - photos des membres, médiathèque,
# couvertures, documents réservés - n'ont eu aucune copie de tout ce
# temps, et le journal affirmait le contraire chaque nuit.
#
# Le volume sur l'hôte EST la donnée que voit le conteneur : vérifié, les
# deux comptent 13 227 fichiers, et MinIO monte le même chemin sur /data.
# L'archiver depuis l'hôte supprime toute dépendance à l'état du
# conteneur : un Storage éteint est désormais sauvegardé quand même.
RACINE_SERVICES="${AMSTC_RACINE_SERVICES:-/data/coolify/services}"
VOLUMES_ST=$(find "$RACINE_SERVICES" -mindepth 3 -maxdepth 3 -type d -path '*/volumes/storage' 2>/dev/null | sort || true)

if [ -z "$CONTENEURS_DB" ]; then
  dire "ERREUR : aucun conteneur de base de données trouvé."
  dire "Conteneurs visibles :"
  docker ps --format '  {{.Names}}'
  exit 1
fi

dire "Bases trouvées   : $(echo "$CONTENEURS_DB" | tr '\n' ' ')"
if [ -z "$VOLUMES_ST" ]; then
  dire "Storage trouvés  : AUCUN sous $RACINE_SERVICES"
  dire "  Si ce serveur héberge un Supabase, c'est une ANOMALIE : les"
  dire "  fichiers ne seront pas sauvegardés. Vérifiez le chemin."
else
  dire "Storage trouvés  : $(echo "$VOLUMES_ST" | wc -l) volume(s)"
  for V in $VOLUMES_ST; do
    dire "  $(basename "$(dirname "$(dirname "$V")")") : $(find "$V" -type f 2>/dev/null | wc -l) fichiers"
  done
fi

# Identifiant de connexion propre à chaque conteneur.
#
# Supabase impose supabase_admin : son POSTGRES_USER vaut « postgres »,
# un rôle qui n'a pas les droits suffisants pour un pg_dumpall complet.
# Les autres conteneurs annoncent leur utilisateur dans POSTGRES_USER
# (« coolify » pour coolify-db, souvent « postgres » ailleurs) : le lire
# évite d'écrire en dur un identifiant qui changerait au prochain
# déploiement.
utilisateur_de() {
  case "$1" in
    supabase-db-*) echo "supabase_admin" ;;
    *) docker exec "$1" printenv POSTGRES_USER 2>/dev/null || echo "postgres" ;;
  esac
}

# Nom court et lisible pour le fichier produit : l'identifiant Coolify
# seul ne dit rien de ce que l'archive contient.
#
# Le suffixe numérique des conteneurs Coolify (db-<uuid>-<numéro>) est
# RETIRÉ : il change à chaque redéploiement, et le garder ferait
# apparaître une nouvelle lignée de fichiers à chaque mise en ligne -
# celui qui restaure verrait plusieurs séries sans savoir laquelle suit
# l'autre.
etiquette_de() {
  local n
  case "$1" in
    coolify-db) echo "coolify-config" ;;
    supabase-db-*) echo "supabase-${1#supabase-db-}" ;;
    db-*) n="${1#db-}"; echo "app-${n%-*}" ;;
    *) echo "$1" ;;
  esac
}

if [ "$MODE_TEST" -eq 1 ]; then
  dire "--- Vérification des accès (aucun fichier écrit) ---"
  for C in $CONTENEURS_DB; do
    PW=$(docker exec "$C" printenv POSTGRES_PASSWORD 2>/dev/null || true)
    if [ -z "$PW" ]; then
      dire "  $C : ECHEC - POSTGRES_PASSWORD introuvable dans le conteneur"
      continue
    fi
    U=$(utilisateur_de "$C")
    # La taille du CLUSTER, pas d'une base nommée : chaque application a
    # la sienne (« plateforme_sanitaire », « coolify »…), et interroger
    # « postgres » en dur afficherait 8 Mo pour une base pleine.
    TAILLE=$(docker exec -e PGPASSWORD="$PW" "$C" \
      psql -U "$U" -h 127.0.0.1 -d postgres -tAc \
      "select pg_size_pretty(sum(pg_database_size(datname))) from pg_database" 2>/dev/null || echo "ECHEC")
    dire "  $C : utilisateur $U, total des bases = ${TAILLE:-ECHEC}  -> $(etiquette_de "$C")"
  done
  for V in $VOLUMES_ST; do
    dire "  $V : $(find "$V" -type f 2>/dev/null | wc -l) fichiers, $(du -sh "$V" 2>/dev/null | cut -f1)"
  done
  dire "Espace disque disponible : $(df -h / | awk 'NR==2{print $4}')"
  dire "--- Fin du test. Si tout est lisible ci-dessus, la sauvegarde réelle fonctionnera. ---"
  exit 0
fi

ECHECS=0

# ---------- Bases de données ----------
for C in $CONTENEURS_DB; do
  FICHIER="${DEST}/${DATE}_$(etiquette_de "$C")_base.sql.gz"
  dire "Dump de $C ..."

  PW=$(docker exec "$C" printenv POSTGRES_PASSWORD 2>/dev/null || true)
  if [ -z "$PW" ]; then
    dire "  ECHEC : mot de passe Postgres introuvable dans $C"
    ECHECS=$((ECHECS + 1))
    continue
  fi
  U=$(utilisateur_de "$C")

  # pg_dumpall : rôles et bases comprises, pour une restauration complète.
  if docker exec -e PGPASSWORD="$PW" "$C" \
       pg_dumpall -U "$U" -h 127.0.0.1 2>/dev/null | gzip > "$FICHIER"; then
    # Un dump interrompu produit un fichier tronqué mais un code de retour 0
    # côté gzip : on vérifie donc que l'archive se relit et se termine bien.
    if gzip -t "$FICHIER" 2>/dev/null && zcat "$FICHIER" | tail -5 | grep -q "PostgreSQL database cluster dump complete"; then
      dire "  OK : $(du -h "$FICHIER" | cut -f1)"
    else
      dire "  ECHEC : dump incomplet ou illisible, fichier supprimé"
      rm -f "$FICHIER"
      ECHECS=$((ECHECS + 1))
    fi
  else
    dire "  ECHEC : pg_dumpall a renvoyé une erreur"
    rm -f "$FICHIER"
    ECHECS=$((ECHECS + 1))
  fi
done

# ---------- Fichiers du Storage (photos des membres) ----------
# Une liste vide n'est PLUS un silence : c'est un échec. C'est tout le
# correctif. Le reste - archiver depuis l'hôte - n'en est que le moyen.
if [ -z "$VOLUMES_ST" ]; then
  dire "ECHEC : aucun volume de Storage à archiver."
  dire "  Les bases sont sauvegardées, les FICHIERS ne le sont pas :"
  dire "  une restauration rendrait des lignes storage.objects pointant"
  dire "  vers des fichiers absents. Vérifiez $RACINE_SERVICES."
  ECHECS=$((ECHECS + 1))
fi

for V in $VOLUMES_ST; do
  UUID=$(basename "$(dirname "$(dirname "$V")")")
  FICHIER="${DEST}/${DATE}_supabase-${UUID}_fichiers.tar.gz"
  dire "Archive des fichiers de $UUID ..."
  # Une archive vide se relit parfaitement : sans ce compte, un Storage
  # devenu illisible passerait pour sauvegardé.
  N=$(find "$V" -type f 2>/dev/null | wc -l)
  if [ "${N:-0}" -eq 0 ]; then
    dire "  ECHEC : le volume $V est VIDE, rien à archiver"
    ECHECS=$((ECHECS + 1))
    continue
  fi
  # nice/ionice : la machine n'a qu'un vCPU et les sites tournent pendant
  # ce temps. Sans cela, comprimer 2 Go affame le proxy et les API.
  if nice -n 19 ionice -c3 tar czf "$FICHIER" -C "$V" . 2>/dev/null \
     && gzip -t "$FICHIER" 2>/dev/null; then
    dire "  OK : $(du -h "$FICHIER" | cut -f1) ($N fichiers)"
  else
    dire "  ECHEC : archive des fichiers illisible, supprimée"
    rm -f "$FICHIER"
    ECHECS=$((ECHECS + 1))
  fi
done

# ---------- Copie hors du serveur ----------
# Sans cette étape, une panne matérielle du VPS emporte aussi les
# sauvegardes : c'est le seul scénario réellement irréversible.
if [ -n "$DISTANT" ]; then
  dire "Envoi vers $DISTANT ..."

  # La clé dédiée doit être NOMMÉE explicitement : elle ne porte pas un
  # des noms que ssh essaie d'office (id_rsa, id_ed25519). Sans -i, la
  # copie échouerait chaque nuit en réclamant un mot de passe que
  # personne n'est là pour saisir.
  CLE="${AMSTC_BACKUP_KEY:-/root/.ssh/storagebox}"
  OPTIONS_SSH="-p ${AMSTC_BACKUP_PORT:-23} -o StrictHostKeyChecking=accept-new -o BatchMode=yes"
  if [ -f "$CLE" ]; then
    # IdentitiesOnly : sans cela ssh présente d'abord toutes les clés du
    # serveur, et la Storage Box coupe la connexion après quelques essais
    # infructueux - la bonne clé n'est alors jamais atteinte.
    OPTIONS_SSH="$OPTIONS_SSH -i $CLE -o IdentitiesOnly=yes"
  else
    dire "  (pas de clé $CLE : on s'en remet aux clés par défaut)"
  fi

  # PAS de --delete, et c'est délibéré. Avec lui, le dépôt distant
  # reflétait le dossier local : raccourcir la rétention ici raccourcissait
  # la sauvegarde là-bas, ce qui vide une copie de secours de son sens.
  # Sans lui, le distant accumule - et c'est « purger_distant », plus bas,
  # qui décide seul de ce qu'il garde.
  #
  # BatchMode interdit toute invite : en cas de problème la copie échoue
  # franchement au lieu de rester bloquée jusqu'au prochain redémarrage.
  ENVOI_OK=0
  if rsync -a -e "ssh $OPTIONS_SSH" "$DEST/" "$DISTANT" 2>&1; then
    dire "  OK"
    ENVOI_OK=1
  else
    dire "  ECHEC : la copie hors serveur n'a pas abouti"
    ECHECS=$((ECHECS + 1))
  fi
else
  dire "ATTENTION : aucune destination distante configurée (AMSTC_BACKUP_REMOTE)."
  dire "Les sauvegardes ne survivraient pas à une panne du VPS."
fi

# ---------- Purge du dépôt distant ----------
# La Storage Box n'offre pas « find » : on ne peut pas y chercher par
# date de fichier. Mais nos noms PORTENT leur date - 2026-11-04_0300_… -
# et c'est plus sûr ainsi : une date lue dans le nom ne bouge pas quand
# rsync recopie un fichier.
#
# Cette fonction efface des sauvegardes. Elle s'abstient donc dès que
# quelque chose ne lui plaît pas, plutôt que de deviner.
purger_distant() {
  [ -z "$DISTANT" ] && return 0

  # Un envoi raté ce soir et une purge quand même, c'est la profondeur
  # qui recule sans que rien ne la remplace.
  if [ "${ENVOI_OK:-0}" -ne 1 ]; then
    dire "  purge distante annulée : l'envoi de ce soir n'a pas abouti"
    return 0
  fi

  local hote chemin liste total aujourdhui lim_f lib_d a_effacer n lot
  hote="${DISTANT%%:*}"
  chemin="${DISTANT#*:}"
  chemin="${chemin%/}"

  liste=$(ssh $OPTIONS_SSH "$hote" ls "$chemin" 2>/dev/null \
          | tr -d '\r' \
          | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}_.+\.(sql|tar)\.gz$')
  total=$(printf '%s\n' "$liste" | grep -c . )

  # Liste vide : soit la connexion a échoué, soit le dépôt est vide.
  # Dans les deux cas il n'y a rien à purger, et surtout rien à deviner.
  if [ "$total" -lt 1 ]; then
    dire "  purge distante ignorée : dépôt illisible ou vide"
    return 0
  fi

  aujourdhui=$(date +%Y%m%d)
  lim_f=$(date -d "-${RETENTION_DISTANT_FICHIERS} days" +%Y%m%d 2>/dev/null) || return 0
  lim_d=$(date -d "-${RETENTION_DISTANT_DUMPS} days" +%Y%m%d 2>/dev/null) || return 0

  a_effacer=""
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    d=$(printf '%s' "$f" | cut -c1-10 | tr -d '-')
    # Une date illisible ou postérieure à aujourd'hui : on ne touche pas.
    case "$d" in ''|*[!0-9]*) continue ;; esac
    [ "$d" -ge "$aujourdhui" ] && continue
    case "$f" in
      *.tar.gz) [ "$d" -lt "$lim_f" ] && a_effacer="$a_effacer $f" ;;
      *.sql.gz) [ "$d" -lt "$lim_d" ] && a_effacer="$a_effacer $f" ;;
    esac
  done <<EOF_LISTE
$liste
EOF_LISTE

  n=$(printf '%s\n' $a_effacer | grep -c . )
  if [ "$n" -lt 1 ]; then
    dire "  purge distante : rien à retirer ($total fichiers conservés)"
    return 0
  fi

  # Garde-fou. Si la purge veut emporter l'essentiel du dépôt, c'est que
  # quelque chose cloche - une horloge déréglée, un paramètre à zéro.
  # On s'arrête et on le dit, plutôt que de vider la sauvegarde.
  if [ "$((n * 10))" -gt "$((total * 7))" ]; then
    dire "  purge distante REFUSEE : $n fichiers sur $total, c'est trop."
    dire "  Vérifiez les rétentions et la date du serveur avant d'insister."
    ECHECS=$((ECHECS + 1))
    return 0
  fi

  if [ "$MODE_TEST" -eq 1 ]; then
    dire "  purge distante (MODE TEST) : $n fichiers seraient retirés sur $total"
    return 0
  fi

  # Par lots : le shell restreint de la Storage Box n'aime pas les
  # lignes de commande sans fin.
  lot=""
  i=0
  for f in $a_effacer; do
    lot="$lot '$chemin/$f'"
    i=$((i + 1))
    if [ "$i" -ge 20 ]; then
      eval "ssh $OPTIONS_SSH '$hote' rm $lot" >/dev/null 2>&1
      lot=""; i=0
    fi
  done
  [ -n "$lot" ] && eval "ssh $OPTIONS_SSH '$hote' rm $lot" >/dev/null 2>&1

  dire "  purge distante : $n fichiers retirés, $((total - n)) conservés"
  dire "  (archives de fichiers ${RETENTION_DISTANT_FICHIERS} j, dumps ${RETENTION_DISTANT_DUMPS} j)"
}

purger_distant

# ---------- Rotation locale ----------
# Le local ne garde que de quoi réparer une bêtise récente ; la
# profondeur est au bout du fil, sur la Storage Box.
find "$DEST" -name '*.sql.gz' -mtime "+${RETENTION_JOURS}" -delete 2>/dev/null
find "$DEST" -name '*.tar.gz' -mtime "+${RETENTION_FICHIERS}" -delete 2>/dev/null

dire "Sauvegardes présentes : $(ls -1 "$DEST"/*.gz 2>/dev/null | wc -l) fichiers, $(du -sh "$DEST" 2>/dev/null | cut -f1)"

if [ "$ECHECS" -gt 0 ]; then
  dire "=== TERMINE AVEC $ECHECS ECHEC(S) ==="
  exit 1
fi
dire "=== Sauvegarde terminée sans erreur ==="
