-- ============================================================================
-- Jeu de test complet pour l'extension pg_recyclebin (PostgreSQL 17)
-- ============================================================================

-- 1. Créer l'extension
CREATE EXTENSION IF NOT EXISTS pg_recyclebin;

-- 2. Créer des tables de test avec des données et des index
CREATE TABLE public.clients (
    id         serial PRIMARY KEY,
    nom        text NOT NULL,
    email      text UNIQUE,
    created_at timestamptz DEFAULT now()
);

INSERT INTO public.clients (nom, email)
SELECT 'Client_' || g, 'client_' || g || '@example.com'
FROM generate_series(1, 5000) g;

CREATE TABLE public.commandes (
    id        serial PRIMARY KEY,
    montant   numeric(10,2),
    ref_code  text
);

INSERT INTO public.commandes (montant, ref_code)
SELECT (random() * 1000)::numeric(10,2), 'CMD-' || g
FROM generate_series(1, 2000) g;

-- 3. Supprimer les deux tables "par erreur"
DROP TABLE public.clients;
DROP TABLE public.commandes;

-- 4. Vérifier que les tables ne sont plus dans public
SELECT table_schema, table_name
FROM information_schema.tables
WHERE table_schema = 'public';

-- 5. Lister le contenu du recyclebin et la taille de chaque table
SELECT id, bin_name, orig_schema, orig_name, owner, dropped_at, total_size
FROM recyclebin.list;

-- 6. Voir la taille totale du recyclebin
SELECT * FROM recyclebin.total_size();

-- 7. Restaurer la table public.clients
DO $$
DECLARE
    v_bin text;
    v_msg text;
BEGIN
    SELECT bin_name INTO v_bin FROM recyclebin.objects WHERE orig_name = 'clients' LIMIT 1;
    SELECT recyclebin.restore(v_bin) INTO v_msg;
    RAISE NOTICE '%', v_msg;
END $$;

-- 8. Vérifier que les 5000 lignes de public.clients sont intactes !
SELECT count(*) AS clients_restored_count FROM public.clients;

-- 9. Vérifier ce qui reste dans le recyclebin (uniquement commandes)
SELECT id, bin_name, orig_schema, orig_name, total_size FROM recyclebin.list;
SELECT * FROM recyclebin.total_size();

-- 10. Purger définitivement la table commandes
DO $$
DECLARE
    v_bin text;
    v_msg text;
BEGIN
    SELECT bin_name INTO v_bin FROM recyclebin.objects WHERE orig_name = 'commandes' LIMIT 1;
    SELECT recyclebin.purge(v_bin) INTO v_msg;
    RAISE NOTICE '%', v_msg;
END $$;

-- 11. Vérifier que le recyclebin est maintenant vide
SELECT * FROM recyclebin.total_size();
