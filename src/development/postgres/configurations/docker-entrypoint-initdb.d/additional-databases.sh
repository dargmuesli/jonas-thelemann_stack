#!/bin/sh

# Gives every additional database its own owner, so that no service needs the superuser.
# The image runs this for an empty cluster only; on an existing one it can be run by hand any number of times.

set -eu

superuser="$(cat /run/secrets/postgres-user)"

create_database() {
    echo "Setting up database '$1' and its owner"

    # Their migrations create roles.
    case "$1" in
        creal | trapparty) attributes="CREATEROLE" ;;
        *) attributes="NOCREATEROLE" ;;
    esac

    psql -v ON_ERROR_STOP=1 -v attributes="$attributes" -v database="$1" --username "$superuser" --dbname postgres --quiet <<-'EOSQL'
        \set owner `cat /run/secrets/postgres-role-:database-username`
        \set password `cat /run/secrets/postgres-role-:database-password`
        SELECT format('CREATE ROLE %I', :'owner') WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'owner') \gexec
        ALTER ROLE :"owner" LOGIN :attributes PASSWORD :'password';
        SELECT format('CREATE DATABASE %I', :'database') WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'database') \gexec
        ALTER DATABASE :"database" OWNER TO :"owner";
EOSQL

    psql -v ON_ERROR_STOP=1 -v database="$1" --username "$superuser" --dbname "$1" --quiet --single-transaction <<-'EOSQL'
        \set owner `cat /run/secrets/postgres-role-:database-username`
        -- `REASSIGN OWNED` refuses to work on the superuser that initialized the cluster, so what it owns is handed over one by one.
        SELECT format('ALTER SCHEMA %I OWNER TO %I', nspname, :'owner')
        FROM pg_namespace
        WHERE nspowner = current_user::regrole AND nspname !~ '^pg_' AND nspname NOT IN ('information_schema', 'postgraphile_watch') \gexec

        SELECT format('ALTER %s %s OWNER TO %I', CASE c.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'S' THEN 'SEQUENCE' WHEN 'c' THEN 'TYPE' ELSE 'TABLE' END, c.oid::regclass, :'owner')
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relowner = current_user::regrole AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'c') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
            -- A sequence that belongs to a column follows its table, and an extension's objects follow the extension.
            AND NOT EXISTS (SELECT FROM pg_depend WHERE classid = 'pg_class'::regclass AND objid = c.oid AND (deptype = 'e' OR c.relkind = 'S' AND deptype IN ('a', 'i'))) \gexec

        SELECT format('ALTER ROUTINE %s OWNER TO %I', p.oid::regprocedure, :'owner')
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE p.proowner = current_user::regrole AND n.nspname !~ '^pg_' AND n.nspname NOT IN ('information_schema', 'postgraphile_watch')
            AND NOT EXISTS (SELECT FROM pg_depend WHERE classid = 'pg_proc'::regclass AND objid = p.oid AND deptype = 'e') \gexec

        SELECT format('ALTER TYPE %s OWNER TO %I', t.oid::regtype, :'owner')
        FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE t.typowner = current_user::regrole AND t.typtype IN ('d', 'e', 'r') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
            AND NOT EXISTS (SELECT FROM pg_depend WHERE classid = 'pg_type'::regclass AND objid = t.oid AND deptype = 'e') \gexec

        -- Default privileges belong to the role that set them, so without this new functions would be executable by everyone again.
        SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC', :'owner')
        FROM pg_default_acl
        WHERE defaclrole = current_user::regrole AND defaclnamespace = 0 AND defaclobjtype = 'f' \gexec
EOSQL

    [ "$attributes" = "CREATEROLE" ] || return 0

    psql -v ON_ERROR_STOP=1 -v database="$1" --username "$superuser" --dbname "$1" --quiet --single-transaction <<-'EOSQL'
        \set owner `cat /run/secrets/postgres-role-:database-username`
        -- The migrations check and revert the roles they create, for which their creator has to be a member of them.
        ALTER ROLE :"owner" SET createrole_self_grant = 'set, inherit';
        -- The same goes for roles that earlier migrations created as superuser.
        SELECT format('GRANT %I TO %I WITH ADMIN TRUE, INHERIT TRUE, SET TRUE', rolname, :'owner')
        FROM pg_roles
        WHERE starts_with(rolname, :'database' || '_') \gexec

        -- PostGraphile reloads its schema on this notification, but only a superuser may create the event triggers for it.
        SELECT NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = 'postgraphile_watch') AS watch_missing \gset
        \if :watch_missing
            CREATE SCHEMA postgraphile_watch;
            CREATE FUNCTION postgraphile_watch.notify_watchers() RETURNS event_trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_notify('postgraphile_watch', '{}'); END $$;
            GRANT USAGE ON SCHEMA postgraphile_watch TO PUBLIC;
            CREATE EVENT TRIGGER postgraphile_watch_ddl ON ddl_command_end EXECUTE FUNCTION postgraphile_watch.notify_watchers();
            CREATE EVENT TRIGGER postgraphile_watch_drop ON sql_drop EXECUTE FUNCTION postgraphile_watch.notify_watchers();
        \endif
EOSQL
}

for database in ${POSTGRES_ADDITIONAL_DBS:-}; do
    create_database "$database"
done
