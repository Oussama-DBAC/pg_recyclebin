# pg_recyclebin

Extension PostgreSQL 17 offrant une corbeille à la Oracle pour sécuriser les commandes `DROP TABLE` : mise en corbeille instantanée, restauration sans perte de données et purge contrôlée.

## Fonctionnement

`pg_recyclebin` utilise le hook `ProcessUtility_hook` de PostgreSQL pour intercepter les commandes `DROP TABLE` :

- La table n'est pas supprimée du disque : elle est déplacée dans le schéma `recyclebin` et renommée de façon unique (`bin$<oid>_<timestamp>`).
- Ses métadonnées (schéma d'origine, nom d'origine, propriétaire, date de suppression) sont enregistrées dans `recyclebin.objects`.
- Les tables temporaires (`TEMP TABLE`) sont ignorées automatiquement.
- Aucune copie de données n'est effectuée : l'opération est instantanée, même sur une table volumineuse, et n'a aucun impact sur les requêtes DML (`SELECT`, `INSERT`, `UPDATE`, `DELETE`).

## Installation sur Linux (PostgreSQL 17)

### Prérequis

```bash
sudo apt update
sudo apt install -y build-essential postgresql-server-dev-17
```

### Compilation et installation

```bash
git clone https://github.com/Oussama-DBAC/pg_recyclebin.git
cd pg_recyclebin
make
sudo make install
```

### Configuration

Ajoutez l'extension dans `postgresql.conf` :

```ini
shared_preload_libraries = 'pg_recyclebin'
```

Redémarrez PostgreSQL :

```bash
sudo systemctl restart postgresql
```

Activez l'extension dans chaque base de données à protéger (ou dans `template1` pour les futures bases) :

```sql
CREATE EXTENSION pg_recyclebin;
```

## Tester rapidement avec Docker

```bash
docker build -t pg17-recyclebin .
docker run -d --name pg_recyclebin_test -e POSTGRES_PASSWORD=postgres -p 5432:5432 pg17-recyclebin
docker exec -i pg_recyclebin_test psql -U postgres < test_recyclebin.sql
```

## Utilisation

### Consulter la corbeille et sa taille

```sql
-- Lister les tables dans la corbeille avec leur taille
SELECT id, bin_name, orig_schema, orig_name, owner, dropped_at, total_size
FROM recyclebin.list;

-- Voir la taille totale occupée par la corbeille
SELECT * FROM recyclebin.total_size();
```

### Restaurer une table

```sql
-- Restaurer à son emplacement et nom d'origine
SELECT recyclebin.restore('bin$16409_851552136764966');

-- Restaurer sous un nouveau nom si une table homonyme existe déjà
SELECT recyclebin.restore('bin$16409_851552136764966', 'clients_recuperes');
```

### Purger la corbeille

```sql
-- Supprimer définitivement une table précise
SELECT recyclebin.purge('bin$16409_851552136764966');

-- Purger les objets supprimés depuis plus de 7 jours
SELECT recyclebin.purge_older_than(interval '7 days');

-- Vider toute la corbeille
SELECT recyclebin.purge_all();
```

### Désactiver ponctuellement (scripts ETL / batch)

```sql
SET pg_recyclebin.enabled = off;
DROP TABLE staging.temp_import;
```

## Recommandations en production

Restreindre l'accès au schéma `recyclebin` aux administrateurs :

```sql
REVOKE ALL ON SCHEMA recyclebin FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA recyclebin FROM PUBLIC;
```

Planifier une purge régulière (via `pg_cron` ou cron système) avec `recyclebin.purge_older_than(...)` pour maîtriser l'espace disque.
