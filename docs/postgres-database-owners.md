# PostgreSQL Database Owners

Every service used to connect as the superuser, so a break-in at one of them exposed the databases of all.
Since stack 19, each database belongs to a role of its own, and only `postgres` itself and `postgres-backup` still know the superuser's password.

An empty cluster is set up that way on its first start, but an existing one has to be converted once.
The services that use the database are down in the meantime, usually for a few minutes.

All commands run in the stack directory on the node that runs `postgres`, in one `sh` or `bash` session, as later steps use the variables of earlier ones.

1. Have a current dump of every database, as described in step 2 of the [major upgrade](postgres-major-upgrade.md).

2. Check which account Nextcloud uses, as it keeps the one it was installed with in its own configuration:

   ```sh
   N=$(sudo docker ps -q -f name=jonas-thelemann_nextcloud.1)
   sudo docker exec -u www-data "$N" php occ config:system:get dbuser
   ```

   Nextcloud usually created `oc_admin` for itself, which is no superuser and can stay.

3. Create the owners' names and passwords:

   ```sh
   create_secret() { printf %s "$2" | sudo docker secret create "$1" -; }
   for database in creal creal-strapi hedgedoc nextcloud trapparty; do
     user=$(openssl rand -hex 8) password=$(openssl rand -hex 24)
     create_secret "postgres-role-$database-username" "$user"
     create_secret "postgres-role-$database-password" "$password"
     case $database in
       creal) creal=$user:$password ;;
       hedgedoc) hedgedoc=$user:$password ;;
       nextcloud) nextcloud_user=$user nextcloud_password=$password ;;
       trapparty) trapparty=$user:$password ;;
     esac
   done
   ```

4. If step 2 printed the superuser's name, switch Nextcloud to its new account, which takes effect with step 7:

   ```sh
   sudo docker exec -u www-data "$N" php occ config:system:set dbpassword --value "$nextcloud_password"
   sudo docker exec -u www-data "$N" sed -i "s/'dbuser' => '[^']*'/'dbuser' => '$nextcloud_user'/" config/config.php
   ```

5. Remove the services that use the database, as Docker only replaces secrets that no service uses, and recreate the connections that contain the superuser's password:

   ```sh
   for service in creal creal-postgraphile creal-strapi hedgedoc nextcloud nextcloud-cron trapparty trapparty-postgraphile; do
     sudo docker service rm "jonas-thelemann_$service"
   done
   sudo docker secret rm creal-postgraphile-owner-connection creal-sqitch-target hedgedoc-db-url trapparty-postgraphile-owner-connection trapparty-sqitch-target
   create_secret creal-postgraphile-owner-connection "postgresql://$creal@postgres:5432/creal"
   create_secret creal-sqitch-target "db:pg://$creal@postgres/creal"
   create_secret hedgedoc-db-url "postgres://$hedgedoc@postgres:5432/hedgedoc"
   create_secret trapparty-postgraphile-owner-connection "postgresql://$trapparty@postgres:5432/trapparty"
   create_secret trapparty-sqitch-target "db:pg://$trapparty@postgres/trapparty"
   ```

6. Deploy the database, and once it answers, create the owners and hand the existing objects over to them.
   The script can be repeated if it is interrupted:

   ```sh
   dargstack deploy -e production --major --services postgres
   C=$(sudo docker ps -q -f name=jonas-thelemann_postgres.1)
   sudo docker exec "$C" sh /docker-entrypoint-initdb.d/additional-databases.sh
   ```

7. Deploy the full release, which brings the removed services back:

   ```sh
   dargstack deploy -e production --major
   ```

## Rolling back

The superuser can still access everything, so the databases stay as they are.
Repeat step 5 with the superuser's name and password in the five connections, undo step 4 if it was needed, and deploy the previous stack release.
