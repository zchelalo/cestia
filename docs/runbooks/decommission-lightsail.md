# Dar de baja Cestia y conservar los datos

Runbook para archivar los datos, eliminar Lightsail por completo y dejar de pagar
por Cestia sin perder la posibilidad de restaurarla en el futuro. La zona
`chelalo.me` y los recursos de otros proyectos **no se tocan**.

> **Regla de corte:** no destruyas la instancia, el disco ni los respaldos de AWS
> hasta que una copia ya guardada fuera de la instancia se haya restaurado por
> completo y la segunda copia se haya verificado. Si algo falla, detente: la
> instancia sigue siendo la fuente de verdad.

## 0. Requisitos

- Acceso al perfil `default` de AWS y al repositorio en GitHub.
- La llave SSH de `cestia-deploy` (la misma que usa el workflow).
- Dos soportes independientes que ya tengas (por ejemplo, un disco externo y otro
  disco o almacenamiento que no dependa del primero). El script no sube nada.
- `gpg`, `jq` y el cliente `pg_restore` de PostgreSQL 17 en la máquina donde
  verificarás la copia.

## 1. Congelar producción

1. Deshabilita el workflow de despliegue y comprueba que no queda ninguna
   ejecución en curso:

   ```bash
   gh workflow disable deploy.yml
   gh run list --workflow=deploy.yml --limit 5
   ```

2. Detén la API y el timer de respaldos para que el archivo sea el último estado
   de la aplicación:

   ```bash
   ssh ubuntu@<ip> 'sudo systemctl stop cestia-api cestia-pg-backup.timer'
   ssh ubuntu@<ip> 'systemctl is-active cestia-api cestia-pg-backup.timer; true'
   ```

   Ambos deben responder `inactive`. Confirma que no quedan escrituras:

   ```bash
   ssh ubuntu@<ip> "sudo -u postgres psql -d cestia -tAc \
     \"SELECT count(*) FROM pg_stat_activity WHERE datname = 'cestia' AND state = 'active'\""
   ```

3. No vuelvas a arrancar la API durante el resto del proceso salvo que decidas
   cancelar la baja.

## 2. Inventariar antes de destruir

Ejecuta y guarda la salida junto al archivo final. Sirve para detectar recursos
creados fuera de Terraform:

```bash
aws lightsail get-instances --region us-east-1
aws lightsail get-disks --region us-east-1
aws lightsail get-static-ips --region us-east-1
aws lightsail get-instance-snapshots --region us-east-1
aws lightsail get-disk-snapshots --region us-east-1
aws s3 ls
aws iam list-users --query 'Users[?contains(UserName, `cestia`)].UserName'
```

Anota los snapshots o usuarios que no aparezcan en el estado de Terraform; se
eliminan a mano en el paso 5.

## 3. Crear el archivo final

El script `infra/lightsail/runtime/scripts/archive-final-backup.sh` produce un
tarball cifrado con el dump de PostgreSQL, un manifiesto con checksums y conteos
por tabla, e instrucciones de restauración. Se ejecuta en la instancia porque la
base de datos solo escucha en local.

1. Súbelo a la instancia:

   ```bash
   scp infra/lightsail/runtime/scripts/archive-final-backup.sh \
     ubuntu@<ip>:/tmp/archive-final-backup.sh
   ssh ubuntu@<ip> 'sudo install -m 0750 /tmp/archive-final-backup.sh /usr/local/sbin/'
   ```

2. Elige una frase de paso y guárdala **fuera** de la instancia y de Git, en un
   gestor de contraseñas. Escríbela en un archivo temporal de la instancia:

   ```bash
   ssh -t ubuntu@<ip> 'umask 077; read -rsp "passphrase: " p; printf "%s\n" "$p" > /tmp/final-passphrase; echo'
   ```

3. Crea el archivo:

   ```bash
   ssh ubuntu@<ip> 'sudo /usr/local/sbin/archive-final-backup.sh \
     --out /var/tmp/cestia-final \
     --passphrase-file /tmp/final-passphrase'
   ```

   El script se niega a ejecutarse si `cestia-api` sigue activa y también a
   escribir un archivo sin cifrar.

4. Descarga el archivo y su checksum, y después borra la copia temporal de la
   instancia:

   ```bash
   ssh ubuntu@<ip> 'sudo chown -R ubuntu /var/tmp/cestia-final'
   scp -r ubuntu@<ip>:/var/tmp/cestia-final ./cestia-final
   ssh ubuntu@<ip> 'shred -u /tmp/final-passphrase; sudo rm -rf /var/tmp/cestia-final'
   ```

Verifica que el manifiesto incluye la migración desplegada y conteos razonables:

```bash
gpg --decrypt cestia-final/*.tar.gz.gpg | tar -xzO --wildcards '*/manifest.json' | jq
```

## 4. Guardar dos copias y verificarlas

1. Copia `cestia-final/*.tar.gz.gpg` y su `.sha256` a los dos soportes elegidos.
   No dejes la única copia en el mismo equipo que descargó el archivo.
2. Verifica cada copia **desde el soporte donde quedó guardada**, no desde el
   archivo original:

   ```bash
   archive-final-backup.sh --verify /media/<soporte>/cestia-final-<stamp>.tar.gz.gpg \
     --passphrase-file ~/.config/cestia-final.passphrase
   ```

   El modo `--verify` comprueba el checksum externo, descifra, valida cada
   miembro del tar, contrasta el checksum del dump con el manifiesto y confirma
   que `pg_restore` puede leerlo. No escribe nada.

3. Anota la fecha, la ruta de cada soporte y el SHA-256 del archivo.

## 5. Prueba de restauración completa

Esta prueba es el requisito para borrar AWS. Hazla desde una copia ya guardada en
un soporte, en una máquina distinta de la instancia:

```bash
gpg --decrypt cestia-final-<stamp>.tar.gz.gpg > /tmp/cestia-final.tar.gz
tar -xzf /tmp/cestia-final.tar.gz -C /tmp
cd /tmp/cestia-final-<stamp>
sha256sum -c SHA256SUMS

docker run -d --name cestia-restore \
  -e POSTGRES_PASSWORD=restore-only -p 55432:5432 postgres:17
until pg_isready -h 127.0.0.1 -p 55432 >/dev/null 2>&1; do sleep 1; done

psql "postgres://postgres:restore-only@localhost:55432/postgres" \
  -c "CREATE ROLE cestia_migrate LOGIN PASSWORD 'restore-only'" \
  -c "CREATE ROLE cestia_app LOGIN PASSWORD 'restore-only'" \
  -c "CREATE DATABASE cestia OWNER cestia_migrate"
pg_restore --exit-on-error --no-owner --no-privileges \
  -d "postgres://postgres:restore-only@localhost:55432/cestia" cestia.dump
```

Compara los conteos del manifiesto con la base restaurada:

```bash
psql "postgres://postgres:restore-only@localhost:55432/cestia" -c "
  SELECT 'users' AS tabla, count(*) FROM users
  UNION ALL SELECT 'groups', count(*) FROM groups
  UNION ALL SELECT 'shopping_lists', count(*) FROM shopping_lists
  UNION ALL SELECT 'shopping_list_items', count(*) FROM shopping_list_items
  UNION ALL SELECT 'purchases', count(*) FROM purchases;"
```

Si los números coinciden, la copia es válida. Si no, **detente**, conserva la
instancia y corrige el respaldo antes de continuar. Cuando termines:

```bash
docker rm -f cestia-restore
```

## 6. Destruir Lightsail

1. Comprueba si este stack gestiona el proveedor OIDC compartido de GitHub:

   ```bash
   terraform -chdir=infra/lightsail state list | grep openid
   ```

   - Si solo aparece `data.aws_iam_openid_connect_provider.github[0]`, el
     proveedor es externo y el `destroy` no lo toca.
   - Si aparece `aws_iam_openid_connect_provider.github[0]` y otro repositorio lo
     usa, pon `create_github_oidc_provider = false` **y** quítalo del estado
     antes de planificar:

     ```bash
     terraform -chdir=infra/lightsail state rm 'aws_iam_openid_connect_provider.github[0]'
     ```

     Cambiar solo la variable no basta: con el recurso aún en el estado, el plan
     de destrucción lo eliminaría y rompería los despliegues de los demás.
2. Retira los `prevent_destroy` de `infra/lightsail/main.tf`
   (`aws_lightsail_disk.data`) y `infra/lightsail/storage.tf`
   (`aws_s3_bucket.backups`). Es el único cambio de Terraform de esta baja.
3. Vacía el bucket de respaldos, incluidas versiones anteriores y marcadores de
   borrado. `force_destroy = false` hace fallar el destroy si queda un objeto:

   ```bash
   bucket=$(terraform -chdir=infra/lightsail output -raw backups_bucket)
   while :; do
     payload=$(aws s3api list-object-versions --bucket "$bucket" --max-keys 1000 --output json |
       jq '{Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key: .Key, VersionId: .VersionId})[:1000])}')
     [ "$(jq '.Objects | length' <<<"$payload")" -gt 0 ] || break
     aws s3api delete-objects --bucket "$bucket" --delete "$payload" >/dev/null
   done
   ```

   Los respaldos diarios ya caducaron o se eliminan aquí; el archivo que importa
   es el del apartado 3 y sus dos copias del apartado 4.

4. Guarda el estado antes de destruirlo y revisa el plan:

   ```bash
   terraform -chdir=infra/lightsail state pull > /tmp/cestia-lightsail.tfstate.json
   terraform -chdir=infra/lightsail plan -destroy -out=/tmp/cestia-destroy.tfplan
   terraform -chdir=infra/lightsail show /tmp/cestia-destroy.tfplan
   ```

   Confirma que solo desaparecen recursos de Cestia: instancia, disco, IP
   estática, firewall, bucket, usuarios IAM, identidad SES, registros DNS del
   subdominio, rol de despliegue y budget. Si aparece la zona `chelalo.me` o un
   recurso compartido, **no apliques**.

5. Aplica y elimina a mano los snapshots detectados en el paso 2:

   ```bash
   terraform -chdir=infra/lightsail apply /tmp/cestia-destroy.tfplan
   aws lightsail delete-instance-snapshot --instance-snapshot-name <nombre>
   aws lightsail delete-disk-snapshot --disk-snapshot-name <nombre>
   ```

   Elimina también las access keys o usuarios `cestia-*` que no estuvieran en
   Terraform. Si `manage_dns = false`, borra a mano los registros `A`, DKIM, `MX`
   y `TXT` de `cestia.chelalo.me` y `mail.cestia.chelalo.me` en la zona
   `chelalo.me`; el `destroy` no los conoce.

## 7. Cerrar el backend de estado

El estado de Terraform sigue viviendo en su bucket S3 y también cuesta. Hazlo al
final, cuando ya no quede nada que destruir.

1. Guarda una copia del estado, sin secretos, junto al archivo de datos:

   ```bash
   terraform -chdir=infra/bootstrap state pull > /tmp/cestia-bootstrap.tfstate.json
   ```

2. Si el bucket de estado es exclusivo de Cestia, elimínalo con la CLI en lugar
   de `terraform destroy`: su propio estado vive dentro y el destroy no puede
   escribir el resultado en un bucket que acaba de borrar. Vacía todas las
   versiones y borra el bucket:

   ```bash
   state_bucket=<bucket-de-estado>
   while :; do
     payload=$(aws s3api list-object-versions --bucket "$state_bucket" --max-keys 1000 --output json |
       jq '{Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key: .Key, VersionId: .VersionId})[:1000])}')
     [ "$(jq '.Objects | length' <<<"$payload")" -gt 0 ] || break
     aws s3api delete-objects --bucket "$state_bucket" --delete "$payload" >/dev/null
   done
   aws s3api delete-bucket --bucket "$state_bucket"
   rm -rf infra/bootstrap/.terraform infra/bootstrap/.terraform.lock.hcl
   ```

   Si el bucket lo comparte otro proyecto, **no lo destruyas**: elimina solo las
   claves `bootstrap/terraform.tfstate` y `production/lightsail/terraform.tfstate`
   y sus versiones.

## 8. Verificación final

```bash
aws lightsail get-instances --region us-east-1 --query 'instances[].name'
aws lightsail get-disks --region us-east-1 --query 'disks[].name'
aws lightsail get-static-ips --region us-east-1 --query 'staticIps[].name'
aws lightsail get-instance-snapshots --region us-east-1 --query 'instanceSnapshots[].name'
aws lightsail get-disk-snapshots --region us-east-1 --query 'diskSnapshots[].[name,fromDiskName]'
aws s3 ls | grep cestia || true
dig +short cestia.chelalo.me
```

- Sin instancias, discos, IPs ni snapshots de Cestia. En los snapshots de disco
  revisa `fromDiskName`: un snapshot con otro nombre puede seguir apuntando al
  disco de Cestia y generar cargos.
- Sin buckets de Cestia (o solo el compartido, sin las claves de Cestia).
- `cestia.chelalo.me` deja de resolver cuando expire el TTL.
- En GitHub, elimina los secretos `AWS_DEPLOY_ROLE_ARN` y `SSH_PRIVATE_KEY` del
  environment `production` y deja el workflow `Deploy` deshabilitado o bórralo en
  un commit posterior.
- El Budget de Cestia se destruye con el stack; revisa Cost Explorer en los días
  siguientes para confirmar que no aparecen cargos nuevos. Los cargos ya
  devengados siguen en la factura del mes.

## Qué conservas

- Dos copias cifradas del dump, su manifiesto y las instrucciones de
  restauración, fuera de AWS.
- El repositorio y el código, que permiten volver a desplegar con una base nueva.
- El estado de Terraform archivado y el inventario del paso 2.

No se conservan la contraseña generada de PostgreSQL, las credenciales de AWS o
SMTP ni la clave de firma de sesiones: cualquier restauración debe generar
credenciales nuevas. El dump sí contiene datos de la aplicación, incluidos
hashes de contraseñas y sesiones existentes; trátalo como material sensible.
