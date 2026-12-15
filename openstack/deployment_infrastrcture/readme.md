# Description de la mise en place de notre infrastructure

Tout les scripts relatifs au déploiement et suppression de notre infrastructure Openstack se trouve dans un dossier /tenant.

- provision.sh (pour mettre en place notre infrastructure)
- destroy.sh (pour retirer notre infrastructure)
- cloud-init.yaml.tpl (template de cloud-init pour nos VMs que le provision.sh va compléter pour avoir les clés ssh stocké dans un autre fichier)
- authorized_keys.txt (contient les clés ssh autorisé pour notre cloud-init)
- mdp.txt (contient le mdp de l'utilisateur de notre projet)
