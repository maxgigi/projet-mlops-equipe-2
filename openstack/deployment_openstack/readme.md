# Kolla-Ansible

## Précision sur notre infrastructure :

La machine de déploiement est également la machine qui servira de controller pour notre Openstack 

---

## Déploiement

### Prérequis sur le user de déploiement (Machine Controller) :

- Ajouter user aux sudo users :

```
su -
usermod -aG sudo user
su - user
```

- Install kolla ansible

```
sudo apt update
sudo apt install -y git python3-dev python3-venv libffi-dev gcc libssl-dev libdbus-glib-1-dev

python3 -m venv ~/kolla-venv
source ~/kolla-venv/bin/activate
pip install -U pip

pip install 'ansible-core>=2.19.1,<2.21'
pip install git+https://opendev.org/openstack/kolla-ansible@stable/2026.1
kolla-ansible install-deps

source ~/kolla-venv/bin/activate     # déjà actif ici
pip install python-openstackclient -c https://releases.openstack.org/constraints/upper/master
pip install python-cinderclient python-heatclient
```

- Vérification

```
ansible --version        # ansible-core 2.19.x ou 2.20.x
pip show kolla-ansible   # version 22.x
pip check                # doit répondre "No broken requirements found"
```

### Prérequis sur tout le monde (Machine Controller + Compute):

- Création user kolla et Installation chrony (pour synchronisation horloge)
```
su -
useradd -m -s /bin/bash kolla
echo "kolla ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/kolla
chmod 440 /etc/sudoers.d/kolla
passwd kolla
apt install ssh
systemctl restart ssh

sudo apt install -y chrony
sudo systemctl enable --now chrony
sleep 20
timedatectl
chronyc tracking
```

- modifier /etc/hosts
```
192.168.X.X    controller  #IP_controller
192.168.X.X    compute1 #IP_compute1
192.168.X.X    compute1 #IP_compute2
```

### Préparation pour le déploiement (Machine Controller) :

- Set up connexion SSH par clé
```
ssh-keygen -t ed25519
ssh-copy-id kolla@<IP_controller>
ssh-copy-id kolla@<IP_compute>
```

- Modification multinode (nano ~/multinode) :
```
[control]
controller ansible_host=192.168.X.X

[network]
controller

[compute]
compute1 ansible_host=192.168.X.X
compute2 ansible_host=192.168.X.X

[monitoring]
controller

[storage]
controller

[deployment]
localhost ansible_connection=local ansible_become=false

[all:vars]
ansible_user=kolla
ansible_become=true

## le reste c'est du default qu'on ne doit pas changer à partir de baremetal children
```

- Modification globals.yml (nano /etc/kolla/globals.yml) :

```
---
kolla_base_distro: "debian"
openstack_release: "2026.1"

network_interface: "enp0s31f6"
neutron_external_interface: "vlan20"
kolla_internal_vip_address: "192.168.50.200"

enable_cinder: "yes"
enable_cinder_backend_lvm: "yes"
cinder_volume_group: "cinder-volumes"
enable_cinder_backup: "no"
enable_heat: "yes"
enable_horizon_heat: "yes"
enable_horizon: "yes"
nova_compute_virt_type: "qemu"

workaround_ansible_issue_8743: true
```


- Si on veut installer cinder (dans le controller toujours):

```
sudo apt install -y lvm2
sudo pvcreate /dev/vdb
sudo vgcreate cinder-volumes /dev/vdb
sudo vgs

sudo modprobe target_core_mod
sudo modprobe iscsi_target_mod
lsmod | grep -E "target_core|iscsi"

echo -e "target_core_mod\niscsi_target_mod" | sudo tee /etc/modules-load.d/iscsi.conf
```

→ dans /etc/kolla/globals.yml (déjà présent dans le globals mis au dessus)

```
enable_cinder: "yes"
enable_cinder_backend_lvm: "yes"
cinder_volume_group: "cinder-volumes"
enable_cinder_backup: "no"
```

### Synchronisation horloges (Machine Controller) :

- Ajouter à chrony.conf (nano /etc/chrony/chrony.conf):

```
local stratum 10
allow 192.168.122.0/24
```

- Restart chrony :

```
sudo systemctl restart chrony
# sudo nft list ruleset | grep -i -B2 -A2 "policy drop"   # pas nécessaire probablement, pour repérer un pare-feu bloquant
```
### Synchronisation horloges (Machines Compute) :

- Ajouter à chrony.conf (nano /etc/chrony/chrony.conf):

```
server 192.168.122.1 iburst
```

- Synchronisaton:

```
sudo systemctl restart chrony
sleep 15
chronyc sources
sudo chronyc makestep
timedatectl
```

### Déploiement (Machine Controller) :

- Vérification accès aux noeuds 

```
ansible -i ~/multinode all -m ping
```

- Déploiement :

```
kolla-ansible bootstrap-servers -i ~/multinode
kolla-ansible prechecks         -i ~/multinode
kolla-ansible deploy            -i ~/multinode
kolla-ansible post-deploy       -i ~/multinode
```

- Vérification post déploiement :

```
kolla-ansible post-deploy -i ~/multinode
pip install python-openstackclient
source /etc/kolla/admin-openrc.sh
openstack service list
openstack compute service list
openstack network agent list
openstack hypervisor list
```
