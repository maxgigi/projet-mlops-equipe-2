# Informations Openstack

---
## Description contenue dossier :

Dans ce dossier vous trouverez des informations à propos de deux aspects distincts de la partie Openstack de ce projet.
La première est consacrée à l'installation d'openstack via Kolla-Ansible sur les machines physiques.
La deuxième décrit la mise en place de l'infrastructure Openstack elle-même (VMs, neutron ...).

---
## Informations générales :

### Architecture VM Openstack :

- 2 Workers
- 1 controller

### Flavor VM :

#### Controller :
- Vcpu : 4
- RAM : 8192
- Disk : 70 Go

#### Worker :
- Vcpu : 2
- RAM : 4096
- Disk : 70 Go

### Check-up au lancement de l'infrastructure physique :

Ces commandes ne sont pas nécessaires au bon fonctionnement de l'infrastructure, mais permettent de faire un état des lieux et de s'assurer que tout va bien.

```
#Avant d'executer les commandes assurer vous d'être dans le bon venv et de run le script admin

openstack service list # Voir si tous les services voulu sont présents dans Opensatck
openstack server list --all-project # Voir les VMs Openstacks
openstack compute service list --service nova-compute --long # affiche la connection aux machines physique

openstack network agent list # Vérifier l'état des agents Openstack, ils doivent tous être up
sudo docker ps --format '{{.Names}}\t{{.Status}}' | grep -E 'neutron|nova' # Voir l'états des conteneurs concernant la partie réseau.

```






