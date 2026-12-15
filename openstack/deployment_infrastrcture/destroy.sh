#!/bin/bash
set -uo pipefail
cd "$(dirname "$0")"

PROJECT=cluster
USER_NAME=test
PASS_FILE=mdp.txt
[ -s "$PASS_FILE" ] || { echo "Erreur : $PASS_FILE absent ou vide"; exit 1; }
USER_PASS=$(head -n1 "$PASS_FILE" | tr -d '\r\n')
NODES="cp worker1 worker2"

export OS_PROJECT_NAME=$PROJECT OS_USERNAME=$USER_NAME OS_PASSWORD=$USER_PASS
unset OS_PROJECT_ID OS_TENANT_ID OS_USER_DOMAIN_ID OS_PROJECT_DOMAIN_ID
export OS_USER_DOMAIN_NAME=Default OS_PROJECT_DOMAIN_NAME=Default

# 1. Détacher le volume (sinon il ne peut pas être supprimé)
openstack server remove volume cp data-cp 2>/dev/null

# 2. Supprimer les VMs
for n in $NODES; do
  openstack server delete --wait $n
done

# 3. Floating IPs du projet
openstack floating ip list -f value -c ID | xargs -r -n1 openstack floating ip delete

# 4. Snapshot puis volume (le snapshot d'abord)
if openstack volume snapshot show snap-data-cp >/dev/null 2>&1; then
  openstack volume snapshot delete --force snap-data-cp
  while openstack volume snapshot show snap-data-cp >/dev/null 2>&1; do sleep 2; done
fi
# attendre que le snapshot disparaisse
while openstack volume snapshot show snap-data-cp >/dev/null 2>&1; do sleep 2; done
openstack volume delete data-cp
while openstack volume show data-cp >/dev/null 2>&1; do sleep 2; done

# 5. Réseau : l'ordre compte (routeur avant subnet, subnet avant network)
openstack router remove subnet router-cluster subnet-cluster
openstack router unset --external-gateway router-cluster
openstack router delete router-cluster
openstack subnet delete subnet-cluster
openstack network delete net-cluster

# 6. Groupe de sécurité et keypair
openstack security group delete sg-cluster
openstack keypair delete cluster-key

echo "=== Ressources restantes ==="
openstack server list
openstack volume list
openstack network list
