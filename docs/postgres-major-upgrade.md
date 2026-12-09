# PostgreSQL Major Upgrade

A PostgreSQL major only reads data directories of its own version, so a release that moves `postgres` to a new major, like 18 to 19 for stack 18, starts with an empty cluster.
Every database of the old cluster is therefore dumped before and restored after the switch.

All commands run on the node that runs `postgres`.

1. Stop the services that write to the database, so no change is made after the dump:

   ```sh
   for service in creal-postgraphile creal-strapi hedgedoc nextcloud nextcloud-cron trapparty-postgraphile; do
     sudo docker service scale "jonas-thelemann_$service=0"
   done
   ```

2. Dump the roles and every database of the cluster:

   ```sh
   C=$(sudo docker ps -q -f name=jonas-thelemann_postgres.1)
   sudo docker exec "$C" sh -c 'pg_dumpall --globals-only -U "$(cat /run/secrets/postgres-user)"' > postgres-globals.sql
   for db in $(sudo docker exec "$C" sh -c 'psql -U "$(cat /run/secrets/postgres-user)" -d postgres -Atc "SELECT datname FROM pg_database WHERE NOT datistemplate AND datname <> '\''postgres'\''"'); do
     sudo docker exec "$C" sh -c "pg_dump -Fc -U \"\$(cat /run/secrets/postgres-user)\" $db" > "postgres-$db.dump"
   done
   ```

3. Switch the database to the new major.
   The image keeps its data in `/var/lib/postgresql/<major>/docker` and refuses to start next to an older one, so the old directory is renamed instead of deleted:

   ```sh
   sudo docker service scale jonas-thelemann_postgres=0
   sudo docker run --rm -v jonas-thelemann_postgres-data:/var/lib/postgresql alpine \
     mv /var/lib/postgresql/18/docker /var/lib/postgresql/18/docker-before-19
   dargstack deploy -e production --major --services postgres
   ```

4. Once the new database answers, restore the roles, where only the superuser is reported as existing already, and then every database, where those the image created on start are restored into and the others are created:

   ```sh
   C=$(sudo docker ps -q -f name=jonas-thelemann_postgres.1)
   sudo docker exec -i "$C" sh -c 'psql -q -U "$(cat /run/secrets/postgres-user)" -d postgres' < postgres-globals.sql
   existing=$(sudo docker exec "$C" sh -c 'psql -U "$(cat /run/secrets/postgres-user)" -d postgres -Atc "SELECT datname FROM pg_database"')
   for f in postgres-*.dump; do
     db=${f#postgres-}; db=${db%.dump}
     if echo "$existing" | grep -qx "$db"; then target="-d $db"; else target="--create -d postgres"; fi
     sudo docker exec -i "$C" sh -c "pg_restore --exit-on-error -U \"\$(cat /run/secrets/postgres-user)\" $target" < "$f" && echo "restored $db"
   done
   ```

5. Deploy the full release, which scales the stopped services back up:

   ```sh
   dargstack deploy -e production --major
   ```

6. Once everything works, remove the old data directory:

   ```sh
   sudo docker run --rm -v jonas-thelemann_postgres-data:/var/lib/postgresql alpine rm -rf /var/lib/postgresql/18
   ```

## Rolling back

Until step 6, the old directory still holds the cluster as it was before the upgrade.
Stop the database, rename the directory back and deploy the previous stack release:

```sh
sudo docker service scale jonas-thelemann_postgres=0
sudo docker run --rm -v jonas-thelemann_postgres-data:/var/lib/postgresql alpine \
  mv /var/lib/postgresql/18/docker-before-19 /var/lib/postgresql/18/docker
dargstack deploy -e production --tag <previous release>
```
